// Independent SCC XCDR2 bytes from FastDDS 3.6.2 / Fast-CDR 2.5.0.
#include <fastcdr/Cdr.h>
#include <fastcdr/FastBuffer.h>
#include <fastdds/dds/xtypes/type_representation/TypeObjectUtils.hpp>
#include <fastdds/dds/xtypes/type_representation/detail/dds_xtypes_typeobjectCdrAux.hpp>
#include <fastdds/utils/md5.hpp>
#include <array>
#include <cstdio>
#include <string>
#include <vector>
namespace xt = eprosima::fastdds::dds::xtypes;
using Bytes = std::vector<uint8_t>;
template<class T> static Bytes encode(const T& value) {
    std::array<char, 65536> bytes{};
    eprosima::fastcdr::FastBuffer buffer(bytes.data(), bytes.size());
    eprosima::fastcdr::Cdr cdr(buffer, eprosima::fastcdr::Cdr::LITTLE_ENDIANNESS, eprosima::fastcdr::CdrVersion::XCDRv2);
    cdr.serialize(value);
    return Bytes(bytes.data(), bytes.data() + cdr.get_serialized_data_length());
}
static xt::EquivalenceHash hash(const Bytes& bytes) {
    eprosima::fastdds::MD5 md5;
    md5.update(bytes.data(), bytes.size()); md5.finalize();
    xt::EquivalenceHash result{};
    std::copy(md5.digest, md5.digest + result.size(), result.begin());
    return result;
}
static xt::TypeIdentifier component(uint8_t kind, const xt::EquivalenceHash& hash, int length, int index) {
    xt::TypeObjectHashId object_hash; object_hash.hash(hash); object_hash._d(kind);
    xt::StronglyConnectedComponentId id;
    id.sc_component_id(object_hash); id.scc_length(length); id.scc_index(index);
    xt::TypeIdentifier result; result.sc_component_id(id); return result;
}
static xt::TypeIdentifier sequence(uint8_t kind, xt::TypeIdentifier element) {
    xt::PlainCollectionHeader header; header.equiv_kind(kind); header.element_flags(1);
    xt::PlainSequenceSElemDefn value; value.header(header); value.bound(0);
    value.element_identifier(eprosima::fastcdr::external<xt::TypeIdentifier>(new xt::TypeIdentifier(element)));
    xt::TypeIdentifier result; result.seq_sdefn(value); return result;
}
static xt::TypeObject object(bool complete, const std::string& name, uint8_t scalar, xt::TypeIdentifier ref, const std::string& peer_name = "peers") {
    xt::TypeIdentifier primitive; primitive._d(scalar);
    xt::TypeObject result;
    if (complete) {
        xt::CompleteStructType type; type.struct_flags(2);
        type.header().detail().type_name(name);
        for (const auto& item : std::vector<std::pair<std::string, xt::TypeIdentifier>>{{"value", primitive}, {peer_name, ref}}) {
            xt::CompleteStructMember member;
            member.common().member_id(type.member_seq().size()); member.common().member_flags(1);
            member.common().member_type_id(item.second); member.detail().name(item.first);
            type.member_seq().push_back(member);
        }
        xt::CompleteTypeObject value; value.struct_type(type); result.complete(value);
    } else {
        xt::MinimalStructType type; type.struct_flags(2);
        for (const auto& item : std::vector<std::pair<std::string, xt::TypeIdentifier>>{{"value", primitive}, {peer_name, ref}}) {
            xt::MinimalStructMember member;
            member.common().member_id(type.member_seq().size()); member.common().member_flags(1);
            member.common().member_type_id(item.second);
            member.detail().name_hash(xt::TypeObjectUtils::name_hash(item.first.c_str()));
            type.member_seq().push_back(member);
        }
        xt::MinimalTypeObject value; value.struct_type(type); result.minimal(value);
    }
    return result;
}
static void save(const std::string& directory, const std::string& name, const Bytes& bytes) {
    FILE* file = std::fopen((directory + "/" + name).c_str(), "wb");
    if (!file || std::fwrite(bytes.data(), 1, bytes.size(), file) != bytes.size()) std::exit(1);
    std::fclose(file);
}
int main(int argc, char** argv) {
    if (argc != 2) return 1;
    const std::string directory = argv[1];
    for (int length : {1, 2, 9}) for (bool complete : {false, true}) {
        const uint8_t kind = complete ? xt::EK_COMPLETE : xt::EK_MINIMAL;
        const std::string prefix = std::to_string(length) + (complete ? ".complete" : ".minimal");
        auto build = [&](const xt::EquivalenceHash& hash) {
            xt::TypeObjectSeq objects;
            for (int index = 1; index <= length; ++index) {
                const int peer = index % length + 1;
                const std::string name = length == 1 ? "scc::Node" : length == 2 ? (index == 1 ? "scc::A" : "scc::B") : "scc::R0" + std::to_string(index);
                objects.push_back(object(complete, name, length == 9 || index == 1 ? xt::TK_UINT32 : xt::TK_UINT16,
                        sequence(kind, component(kind, hash, length, peer))));
            }
            return objects;
        };
        auto placeholder = build({});
        auto bytes = encode(placeholder);
        save(directory, prefix + ".placeholder-sequence.bin", bytes);
        auto digest = hash(bytes);
        save(directory, prefix + ".hash.bin", Bytes(digest.begin(), digest.end()));
        auto final = build(digest);
        save(directory, prefix + ".sequence.bin", encode(final));
        for (int index = 1; index <= length; ++index) {
            save(directory, prefix + "." + std::to_string(index) + ".bin", encode(final[index - 1]));
            save(directory, prefix + "." + std::to_string(index) + ".id.bin", encode(component(kind, digest, length, index)));
        }
    }
    // A non-aligned member end exercises the padding between TypeObjects.
    auto unaligned = [&](const xt::EquivalenceHash& digest) {
        xt::TypeObjectSeq objects;
        objects.push_back(object(true, "scc::A", xt::TK_UINT32,
                sequence(xt::EK_COMPLETE, component(xt::EK_COMPLETE, digest, 2, 2)), "children"));
        objects.push_back(object(true, "scc::B", xt::TK_UINT16,
                sequence(xt::EK_COMPLETE, component(xt::EK_COMPLETE, digest, 2, 1)), "children"));
        return objects;
    };
    const auto placeholder = encode(unaligned({}));
    const auto digest = hash(placeholder);
    save(directory, "unaligned.complete.placeholder-sequence.bin", placeholder);
    save(directory, "unaligned.complete.hash.bin", Bytes(digest.begin(), digest.end()));
    const auto members = unaligned(digest);
    save(directory, "unaligned.complete.1.bin", encode(members[0]));
    save(directory, "unaligned.complete.2.bin", encode(members[1]));

}
