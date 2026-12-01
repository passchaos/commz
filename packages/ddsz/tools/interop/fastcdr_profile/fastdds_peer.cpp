#include "sample.hpp"
#include <fastdds/dds/domain/DomainParticipantFactory.hpp>
#include <fastdds/dds/domain/DomainParticipant.hpp>
#include <fastdds/dds/publisher/Publisher.hpp>
#include <fastdds/dds/publisher/DataWriter.hpp>
#include <fastdds/dds/subscriber/Subscriber.hpp>
#include <fastdds/dds/subscriber/DataReader.hpp>
#include <fastdds/dds/topic/TypeSupport.hpp>
#include <fastdds/dds/topic/Topic.hpp>
#include <fastdds/dds/topic/TopicDataType.hpp>
#include <fastdds/dds/xtypes/dynamic_types/DynamicTypeBuilderFactory.hpp>
#include <fastdds/dds/xtypes/dynamic_types/DynamicPubSubType.hpp>
#include <fastdds/dds/xtypes/dynamic_types/MemberDescriptor.hpp>
#include <fastdds/dds/xtypes/dynamic_types/TypeDescriptor.hpp>
#include <fastdds/dds/xtypes/dynamic_types/AnnotationDescriptor.hpp>
#include <fastdds/rtps/transport/UDPv4TransportDescriptor.hpp>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <thread>

using namespace eprosima::fastdds::dds;
namespace xt = eprosima::fastdds::dds::xtypes;
using eprosima::fastdds::rtps::SerializedPayload_t;
using eprosima::fastdds::rtps::InstanceHandle_t;

static DynamicType::_ref_type make_type(bool mutable_type) {
    auto factory = DynamicTypeBuilderFactory::get_instance();
    auto ed = traits<TypeDescriptor>::make_shared();
    ed->kind(xt::TK_ENUM); ed->name("ProfileColor"); ed->extensibility_kind(ExtensibilityKind::FINAL);
    auto eb = factory->create_type(ed);
    for (const char* name : {"RED", "GREEN", "BLUE"}) {
        auto md = traits<MemberDescriptor>::make_shared();
        md->name(name); md->type(factory->get_primitive_type(xt::TK_INT32));
        if (eb->add_member(md) != RETCODE_OK) std::exit(1);
    }
    auto sd = traits<TypeDescriptor>::make_shared();
    sd->kind(xt::TK_STRUCTURE); sd->name(mutable_type ? "MutableProfileSample" : "ProfileSample");
    sd->extensibility_kind(mutable_type ? ExtensibilityKind::MUTABLE : ExtensibilityKind::FINAL);
    auto builder = factory->create_type(sd);
    auto uint_type = factory->get_primitive_type(xt::TK_UINT32);
    auto colors = factory->create_sequence_type(eb->build(), LENGTH_UNLIMITED)->build();
    auto attrs = factory->create_map_type(factory->create_string_type(LENGTH_UNLIMITED)->build(), uint_type, LENGTH_UNLIMITED)->build();
    for (const auto& member : std::vector<std::pair<std::string, DynamicType::_ref_type>>{{"id", uint_type}, {"colors", colors}, {"attrs", attrs}, {"tail", uint_type}}) {
        auto md = traits<MemberDescriptor>::make_shared();
        md->name(member.first); md->type(member.second);
        if (builder->add_member(md) != RETCODE_OK) std::exit(1);
    }
    if (std::getenv("DDSZ_PROFILE_ANNOTATED")) {
        auto descriptor = traits<TypeDescriptor>::make_shared();
        descriptor->kind(xt::TK_ANNOTATION); descriptor->name("ProfileMarker");
        auto annotation_builder = factory->create_type(descriptor);
        auto parameter = traits<MemberDescriptor>::make_shared();
        parameter->name("revision"); parameter->type(uint_type); parameter->default_value("7");
        if (!annotation_builder || annotation_builder->add_member(parameter) != RETCODE_OK) std::exit(1);
        auto annotation = traits<AnnotationDescriptor>::make_shared();
        annotation->type(annotation_builder->build());
        if (annotation->set_value("revision", "11") != RETCODE_OK ||
                builder->apply_annotation(annotation) != RETCODE_OK ||
                builder->apply_annotation_to_member(0, annotation) != RETCODE_OK) std::exit(1);
    }
    return builder->build();
}

class ProfileType : public TopicDataType {
    bool mutable_;
public:
    explicit ProfileType(bool mut) : mutable_(mut) {
        set_name(mut ? "MutableProfileSample" : "ProfileSample");
        max_serialized_type_size = 4096;
        auto type = make_type(mut);
        if (!type) std::exit(1);
        DynamicPubSubType registered(type);
        registered.register_type_object_representation();
        type_identifiers_ = registered.type_identifiers();
        for (const auto& identifier : {type_identifiers_.type_identifier1(), type_identifiers_.type_identifier2()}) {
            std::fprintf(stderr, "profile type_id=%02x hash=", identifier._d());
            if (identifier._d() == xt::EK_MINIMAL || identifier._d() == xt::EK_COMPLETE)
                for (auto byte : identifier.equivalence_hash()) std::fprintf(stderr, "%02x", byte);
            std::fprintf(stderr, "\n");
        }
        if (type_identifiers_.type_identifier1()._d() == xt::TK_NONE) std::exit(1);
        if (const char* directory = std::getenv("DDSZ_PROFILE_ORACLES")) {
            auto& registry = DomainParticipantFactory::get_instance()->type_object_registry();
            xt::TypeInformation info;
            if (registry.get_type_information(type_identifiers_, info, true) != RETCODE_OK) std::exit(1);
            if (info.minimal().dependent_typeids().size() != 1 || info.complete().dependent_typeids().size() != 1) std::exit(1);
            for (const auto& entry : std::vector<std::pair<std::string, xt::TypeIdentifier>>{
                    {get_name(), type_identifiers_.type_identifier1()},
                    {get_name(), type_identifiers_.type_identifier2()},
                    {"ProfileColor", info.minimal().dependent_typeids()[0].type_id()},
                    {"ProfileColor", info.complete().dependent_typeids()[0].type_id()}}) {
                const auto& name = entry.first;
                const auto& identifier = entry.second;
                xt::TypeObject object;
                if (registry.get_type_object(identifier, object) != RETCODE_OK) std::exit(1);
                char bytes[8192]{};
                eprosima::fastcdr::FastBuffer buffer(bytes, sizeof(bytes));
                eprosima::fastcdr::Cdr cdr(buffer, eprosima::fastcdr::Cdr::LITTLE_ENDIANNESS, eprosima::fastcdr::CdrVersion::XCDRv2);
                cdr.serialize(object);
                std::string path = std::string(directory) + "/" + name + (identifier._d() == xt::EK_MINIMAL ? ".minimal.bin" : ".complete.bin");
                FILE* file = std::fopen(path.c_str(), "wb");
                if (!file) std::exit(1);
                std::fwrite(bytes, 1, cdr.get_serialized_data_length(), file); std::fclose(file);
            }
        }
    }
    bool serialize(const void* const data, SerializedPayload_t& payload, DataRepresentationId_t representation) override {
        try {
            using namespace eprosima::fastcdr;
            FastBuffer buffer(reinterpret_cast<char*>(payload.data), payload.max_size);
            Cdr cdr(buffer, Cdr::LITTLE_ENDIANNESS, representation == XCDR2_DATA_REPRESENTATION ? CdrVersion::XCDRv2 : CdrVersion::XCDRv1);
            cdr.set_encoding_flag(representation == XCDR2_DATA_REPRESENTATION ? (mutable_ ? PL_CDR2 : PLAIN_CDR2) : PLAIN_CDR);
            cdr.serialize_encapsulation();
            cdr.serialize(*static_cast<const ProfileSample*>(data));
            payload.length = static_cast<uint32_t>(cdr.get_serialized_data_length());
            payload.encapsulation = mutable_ ? 0x000b : 0x0007;
            return true;
        } catch (...) { return false; }
    }
    bool deserialize(SerializedPayload_t& payload, void* data) override {
        try {
            using namespace eprosima::fastcdr;
            auto& value = *static_cast<ProfileSample*>(data); value.mutable_type = mutable_;
            FastBuffer buffer(reinterpret_cast<char*>(payload.data), payload.length);
            Cdr cdr(buffer); cdr.read_encapsulation(); cdr.deserialize(value);
            return true;
        } catch (...) { return false; }
    }
    uint32_t calculate_serialized_size(const void* const, DataRepresentationId_t) override { return 4096; }
    void* create_data() override { auto* p = new ProfileSample; p->mutable_type = mutable_; return p; }
    void delete_data(void* data) override { delete static_cast<ProfileSample*>(data); }
    bool compute_key(SerializedPayload_t&, InstanceHandle_t&, bool) override { return false; }
    bool compute_key(const void* const, InstanceHandle_t&, bool) override { return false; }
};

int main(int argc, char** argv) {
    const bool pub = argc > 1 && std::string(argv[1]) == "pub";
    const bool mut = argc > 2 && std::string(argv[2]) == "mutable";
    const int seconds = argc > 3 ? std::atoi(argv[3]) : 6;
    const uint32_t domain = argc > 4 ? std::atoi(argv[4]) : 0;
    auto factory = DomainParticipantFactory::get_instance();
    auto qos = PARTICIPANT_QOS_DEFAULT;
    qos.transport().use_builtin_transports = false;
    qos.transport().user_transports.push_back(std::make_shared<eprosima::fastdds::rtps::UDPv4TransportDescriptor>());
    auto participant = factory->create_participant(domain, qos);
    if (!participant) return 1;
    TypeSupport type(new ProfileType(mut));
    if (type.register_type(participant) != RETCODE_OK) return 1;
    auto topic = participant->create_topic(mut ? "ddsz/profile_mutable" : "ddsz/profile", type.get_type_name(), TOPIC_QOS_DEFAULT);
    if (!topic) return 1;
    auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(seconds);
    unsigned count = 0, empty = 0, wrong = 0;
    ProfileSample sample; sample.mutable_type = mut;
    if (pub) {
        auto publisher = participant->create_publisher(PUBLISHER_QOS_DEFAULT);
        auto wq = DATAWRITER_QOS_DEFAULT;
        wq.reliability().kind = RELIABLE_RELIABILITY_QOS; wq.history().depth = 32;
        wq.representation().m_value = {XCDR2_DATA_REPRESENTATION}; wq.data_sharing().off();
        auto writer = publisher->create_datawriter(topic, wq);
        if (!writer) return 1;
        while (std::chrono::steady_clock::now() < deadline) {
            sample.colors = (count & 1) ? std::vector<ProfileColor>{} : std::vector<ProfileColor>{ProfileColor::RED, ProfileColor::BLUE};
            sample.attrs = (count & 1) ? std::map<std::string, uint32_t>{} : std::map<std::string, uint32_t>{{"alpha", 1}, {"beta", 2}};
            if (writer->write(&sample) != RETCODE_OK) return 1;
            count++; std::this_thread::sleep_for(std::chrono::milliseconds(100));
        }
    } else {
        auto subscriber = participant->create_subscriber(SUBSCRIBER_QOS_DEFAULT);
        auto rq = DATAREADER_QOS_DEFAULT;
        rq.reliability().kind = RELIABLE_RELIABILITY_QOS; rq.history().depth = 32;
        rq.representation().m_value = {XCDR2_DATA_REPRESENTATION}; rq.data_sharing().off();
        rq.type_consistency().m_kind = ALLOW_TYPE_COERCION; rq.type_consistency().m_force_type_validation = true; rq.type_consistency().m_prevent_type_widening = true;
        auto reader = subscriber->create_datareader(topic, rq);
        if (!reader) return 1;
        while (std::chrono::steady_clock::now() < deadline) {
            SampleInfo info;
            if (reader->take_next_sample(&sample, &info) == RETCODE_OK && info.valid_data) {
                if (!valid(sample)) wrong++;
                else { count++; if (sample.colors.empty()) empty++; }
            } else std::this_thread::sleep_for(std::chrono::milliseconds(2));
        }
    }
    std::printf("FASTDDS_PROFILE_%s type=%s count=%u empty=%u wrong=%u\n", pub ? "PUB" : "SUB", mut ? "mutable" : "final", count, empty, wrong);
    participant->delete_contained_entities(); factory->delete_participant(participant);
    return pub || (wrong == 0 && empty > 0 && count > empty) ? 0 : 1;
}
