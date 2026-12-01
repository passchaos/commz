// Probe: does FastDDS 3.6.2 match endpoints whose structs differ only by
// primitive widening (writer int8 member, reader int16 member) under the same
// type name, and does it deliver data?
//
// Usage: widen_probe <writer|reader> <primitive-kind> [domain]
//   primitive-kind: int8, int16, int32, uint8, uint16, float32, float64

#include <chrono>
#include <cstdint>
#include <cstring>
#include <iostream>
#include <string>
#include <thread>

#include <fastdds/dds/domain/DomainParticipant.hpp>
#include <fastdds/dds/domain/DomainParticipantFactory.hpp>
#include <fastdds/dds/publisher/DataWriter.hpp>
#include <fastdds/dds/publisher/Publisher.hpp>
#include <fastdds/dds/subscriber/DataReader.hpp>
#include <fastdds/dds/subscriber/SampleInfo.hpp>
#include <fastdds/dds/subscriber/Subscriber.hpp>
#include <fastdds/dds/topic/Topic.hpp>
#include <fastdds/dds/topic/TypeSupport.hpp>
#include <fastdds/dds/xtypes/dynamic_types/DynamicData.hpp>
#include <fastdds/dds/xtypes/dynamic_types/DynamicDataFactory.hpp>
#include <fastdds/dds/xtypes/dynamic_types/DynamicPubSubType.hpp>
#include <fastdds/dds/xtypes/dynamic_types/DynamicType.hpp>
#include <fastdds/dds/xtypes/dynamic_types/DynamicTypeBuilder.hpp>
#include <fastdds/dds/xtypes/dynamic_types/DynamicTypeBuilderFactory.hpp>
#include <fastdds/dds/xtypes/dynamic_types/MemberDescriptor.hpp>
#include <fastdds/dds/xtypes/dynamic_types/TypeDescriptor.hpp>

using namespace eprosima::fastdds::dds;

static TypeKind kind_from_string(const std::string& s)
{
    if (s == "int8") return TK_INT8;
    if (s == "int16") return TK_INT16;
    if (s == "int32") return TK_INT32;
    if (s == "uint8") return TK_UINT8;
    if (s == "uint16") return TK_UINT16;
    if (s == "float32") return TK_FLOAT32;
    if (s == "float64") return TK_FLOAT64;
    return TK_NONE;
}

static DynamicType::_ref_type make_type(TypeKind kind)
{
    auto factory = DynamicTypeBuilderFactory::get_instance();

    TypeDescriptor::_ref_type td {traits<TypeDescriptor>::make_shared()};
    td->kind(TK_STRUCTURE);
    td->name("WidenProbe");
    auto builder = factory->create_type(td);
    if (!builder)
    {
        std::cerr << "create_type failed" << std::endl;
        return nullptr;
    }

    MemberDescriptor::_ref_type md {traits<MemberDescriptor>::make_shared()};
    md->name("v");
    md->id(0);
    md->type(factory->get_primitive_type(kind));
    if (RETCODE_OK != builder->add_member(md))
    {
        std::cerr << "add_member failed" << std::endl;
        return nullptr;
    }
    return builder->build();
}

static bool is_float_kind(TypeKind k)
{
    return k == TK_FLOAT32 || k == TK_FLOAT64;
}

static void set_value(DynamicData::_ref_type& data, TypeKind kind, double value)
{
    switch (kind)
    {
        case TK_INT8:
            data->set_int8_value(0, static_cast<int8_t>(value));
            break;
        case TK_INT16:
            data->set_int16_value(0, static_cast<int16_t>(value));
            break;
        case TK_INT32:
            data->set_int32_value(0, static_cast<int32_t>(value));
            break;
        case TK_UINT8:
            data->set_uint8_value(0, static_cast<uint8_t>(value));
            break;
        case TK_UINT16:
            data->set_uint16_value(0, static_cast<uint16_t>(value));
            break;
        case TK_FLOAT32:
            data->set_float32_value(0, static_cast<float>(value));
            break;
        case TK_FLOAT64:
            data->set_float64_value(0, value);
            break;
        default:
            break;
    }
}

static void print_value(DynamicData::_ref_type& data, TypeKind kind, const char* label)
{
    std::cout << label << " kind=" << static_cast<int>(kind) << " ";
    switch (kind)
    {
        case TK_INT8:
        {
            int8_t v = 0;
            ReturnCode_t rc = data->get_int8_value(v, 0);
            std::cout << "int8 rc=" << rc << " v=" << static_cast<int>(v);
            break;
        }
        case TK_INT16:
        {
            int16_t v = 0;
            ReturnCode_t rc = data->get_int16_value(v, 0);
            std::cout << "int16 rc=" << rc << " v=" << v;
            break;
        }
        case TK_INT32:
        {
            int32_t v = 0;
            ReturnCode_t rc = data->get_int32_value(v, 0);
            std::cout << "int32 rc=" << rc << " v=" << v;
            break;
        }
        case TK_UINT8:
        {
            uint8_t v = 0;
            ReturnCode_t rc = data->get_uint8_value(v, 0);
            std::cout << "uint8 rc=" << rc << " v=" << static_cast<unsigned>(v);
            break;
        }
        case TK_UINT16:
        {
            uint16_t v = 0;
            ReturnCode_t rc = data->get_uint16_value(v, 0);
            std::cout << "uint16 rc=" << rc << " v=" << v;
            break;
        }
        case TK_FLOAT32:
        {
            float v = 0;
            ReturnCode_t rc = data->get_float32_value(v, 0);
            std::cout << "float32 rc=" << rc << " v=" << v;
            break;
        }
        case TK_FLOAT64:
        {
            double v = 0;
            ReturnCode_t rc = data->get_float64_value(v, 0);
            std::cout << "float64 rc=" << rc << " v=" << v;
            break;
        }
        default:
            std::cout << "unknown kind";
            break;
    }
    std::cout << std::endl;
}

int main(int argc, char** argv)
{
    if (argc < 3)
    {
        std::cerr << "usage: " << argv[0] << " <writer|reader> <primitive-kind> [domain]" << std::endl;
        return 2;
    }
    const std::string role = argv[1];
    TypeKind kind = kind_from_string(argv[2]);
    if (kind == TK_NONE)
    {
        std::cerr << "bad primitive kind" << std::endl;
        return 2;
    }
    DomainId_t domain = (argc > 3) ? static_cast<DomainId_t>(std::stoi(argv[3])) : 231;

    auto participant = DomainParticipantFactory::get_instance()->create_participant(
        domain, PARTICIPANT_QOS_DEFAULT, nullptr, StatusMask::none());
    if (!participant)
    {
        std::cerr << "participant creation failed" << std::endl;
        return 3;
    }

    auto dynamic_type = make_type(kind);
    if (!dynamic_type)
    {
        return 3;
    }

    auto data = DynamicDataFactory::get_instance()->create_data(dynamic_type);
    if (!data)
    {
        std::cerr << "create_data failed" << std::endl;
        return 3;
    }

    TypeSupport type(new DynamicPubSubType(dynamic_type));
    if (RETCODE_OK != type.register_type(participant))
    {
        std::cerr << "register_type failed" << std::endl;
        return 3;
    }
    std::cout << "registered type name='" << type.get_type_name() << "'" << std::endl;

    auto topic = participant->create_topic("WidenProbeTopic", type.get_type_name(), TOPIC_QOS_DEFAULT);
    if (!topic)
    {
        std::cerr << "create_topic failed" << std::endl;
        return 3;
    }

    int exit_code = 0;

    if (role == "writer")
    {
        auto publisher = participant->create_publisher(PUBLISHER_QOS_DEFAULT);
        auto writer = publisher ? publisher->create_datawriter(topic, DATAWRITER_QOS_DEFAULT) : nullptr;
        if (!writer)
        {
            std::cerr << "create_datawriter failed" << std::endl;
            return 3;
        }

        bool matched = false;
        for (int i = 0; i < 60; ++i)
        {
            PublicationMatchedStatus st{};
            if (RETCODE_OK == writer->get_publication_matched_status(st) && st.current_count > 0)
            {
                matched = true;
                std::cout << "MATCHED current_count=" << st.current_count << " at_ms=" << (i * 100) << std::endl;
                break;
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(100));
        }

        if (!matched)
        {
            std::cout << "NO_MATCH after 6000ms" << std::endl;
            exit_code = 10;
        }
        else
        {
            set_value(data, kind, -5.0);
            for (int i = 0; i < 5; ++i)
            {
                ReturnCode_t rc = writer->write(&data);
                std::cout << "write rc=" << rc << " seq=" << i << std::endl;
                std::this_thread::sleep_for(std::chrono::milliseconds(50));
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(300));
        }
        participant->delete_contained_entities();
    }
    else if (role == "reader")
    {
        auto subscriber = participant->create_subscriber(SUBSCRIBER_QOS_DEFAULT);
        auto reader = subscriber ? subscriber->create_datareader(topic, DATAREADER_QOS_DEFAULT) : nullptr;
        if (!reader)
        {
            std::cerr << "create_datareader failed" << std::endl;
            return 3;
        }

        int received = 0;
        int matched_seen = 0;
        for (int i = 0; i < 80; ++i)
        {
            SubscriptionMatchedStatus st{};
            if (RETCODE_OK == reader->get_subscription_matched_status(st) && st.current_count > 0)
            {
                if (matched_seen == 0)
                {
                    std::cout << "MATCHED current_count=" << st.current_count << " at_ms=" << (i * 100) << std::endl;
                }
                matched_seen = st.current_count;
            }

            SampleInfo info;
            ReturnCode_t rc = reader->take_next_sample(&data, &info);
            if (rc == RETCODE_OK)
            {
                std::cout << "SAMPLE valid_data=" << info.valid_data
                          << " instance_state=" << info.instance_state
                          << " source_timestamp=" << info.source_timestamp.seconds() << "."
                          << info.source_timestamp.nanosec() << std::endl;
                if (info.valid_data)
                {
                    ++received;
                    print_value(data, kind, "decoded");
                }
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(100));
        }

        if (matched_seen == 0)
        {
            std::cout << "NO_MATCH after 8000ms" << std::endl;
            exit_code = 10;
        }
        else if (received == 0)
        {
            std::cout << "MATCHED_BUT_NO_DATA" << std::endl;
            exit_code = 11;
        }
        else
        {
            std::cout << "RECEIVED samples=" << received << std::endl;
        }
        participant->delete_contained_entities();
    }
    else
    {
        std::cerr << "role must be writer or reader" << std::endl;
        return 2;
    }

    DynamicDataFactory::get_instance()->delete_data(data);
    DomainParticipantFactory::get_instance()->delete_participant(participant);
    return exit_code;
}
