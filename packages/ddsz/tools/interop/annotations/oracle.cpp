// Annotation TypeObject oracles from FastDDS 3.6.2 / Fast-CDR 2.5.0.
#include <fastcdr/Cdr.h>
#include <fastcdr/FastBuffer.h>
#include <fastdds/dds/domain/DomainParticipantFactory.hpp>
#include <fastdds/dds/xtypes/type_representation/TypeObjectUtils.hpp>
#include <fastdds/dds/xtypes/type_representation/detail/dds_xtypes_typeobjectCdrAux.hpp>
#include <array>
#include <cstdio>
#include <string>
#include <vector>
namespace xt = eprosima::fastdds::dds::xtypes;
using Bytes = std::vector<uint8_t>;
using Registry = eprosima::fastdds::dds::xtypes::ITypeObjectRegistry;
template<class T> static Bytes encode(const T& object) {
    std::array<char, 65536> data{};
    eprosima::fastcdr::FastBuffer buffer(data.data(), data.size());
    eprosima::fastcdr::Cdr cdr(buffer, eprosima::fastcdr::Cdr::LITTLE_ENDIANNESS, eprosima::fastcdr::CdrVersion::XCDRv2);
    cdr.serialize(object); return Bytes(data.data(), data.data() + cdr.get_serialized_data_length());
}
static void save(const std::string& path, const Bytes& bytes) {
    FILE* file = std::fopen(path.c_str(), "wb");
    if (!file || std::fwrite(bytes.data(), 1, bytes.size(), file) != bytes.size()) std::exit(1);
    std::fclose(file);
}
static xt::TypeIdentifier primitive(uint8_t kind) { xt::TypeIdentifier id; id._d(kind); return id; }
static xt::TypeIdentifier stringId(bool wide) {
    xt::StringSTypeDefn value; value.bound(128);
    xt::TypeIdentifier id;
    id.string_sdefn(value); if (wide) id._d(xt::TI_STRING16_SMALL);
    return id;
}
static xt::TypeObject wrap(xt::CompleteTypeObject value) { xt::TypeObject out; out.complete(value); return out; }
static xt::TypeIdentifier completeId(const xt::TypeIdentifierPair& ids) {
    return ids.type_identifier1()._d() == xt::EK_COMPLETE ? ids.type_identifier1() : ids.type_identifier2();
}
static xt::TypeIdentifierPair record(Registry& registry, const std::string& directory, const std::string& name, const xt::TypeObject& object) {
    xt::TypeIdentifierPair ids;
    if (registry.register_type_object("anno::" + name, object.complete(), ids) != eprosima::fastdds::dds::RETCODE_OK) std::exit(1);
    for (const auto& id : {ids.type_identifier1(), ids.type_identifier2()}) {
        xt::TypeObject stored;
        if (registry.get_type_object(id, stored) != eprosima::fastdds::dds::RETCODE_OK) std::exit(1);
        save(directory + "/" + name + (id._d() == xt::EK_MINIMAL ? ".minimal.bin" : ".complete.bin"), encode(stored));
    }
    return ids;
}
static xt::AppliedAnnotationSeq application(xt::TypeIdentifier id) {
    xt::AppliedAnnotation annotation; annotation.annotation_typeid(id);
    xt::AppliedAnnotationParameterSeq parameters;
    xt::AnnotationParameterValue flag; flag.boolean_value(false);
    xt::AppliedAnnotationParameter a; a.paramname_hash(xt::TypeObjectUtils::name_hash("enabled")); a.value(flag);
    xt::TypeObjectUtils::add_applied_annotation_parameter(parameters, a);
    xt::AnnotationParameterValue label; label.string8_value("applied annotation");
    a.paramname_hash(xt::TypeObjectUtils::name_hash("label")); a.value(label);
    xt::TypeObjectUtils::add_applied_annotation_parameter(parameters, a);
    annotation.param_seq(parameters);
    return {annotation};
}
static xt::AppliedBuiltinMemberAnnotations memberAnnotations() {
    xt::AppliedBuiltinMemberAnnotations value; value.unit(std::string("m/s")); value.hash_id(std::string("stable_id"));
    xt::AnnotationParameterValue min, max; min.int32_value(-50); max.int32_value(50);
    value.min(min); value.max(max); return value;
}
static xt::CompleteTypeDetail detail(const std::string& name, const xt::AppliedAnnotationSeq& custom) {
    xt::CompleteTypeDetail result; result.type_name(name); result.ann_custom(custom);
    xt::AppliedVerbatimAnnotation text; text.placement("before"); text.language("c++"); text.text("SDK annotation oracle");
    xt::AppliedBuiltinTypeAnnotations builtin; builtin.verbatim(text); result.ann_builtin(builtin); return result;
}
int main(int argc, char** argv) {
    if (argc != 2) return 1;
    const std::string directory = argv[1];
    auto& registry = eprosima::fastdds::dds::DomainParticipantFactory::get_instance()->type_object_registry();
    xt::CompleteEnumeratedType enumeration; enumeration.header().common().bit_bound(32); enumeration.header().detail().type_name("anno::Level");
    for (int i = 0; i < 2; ++i) { xt::CompleteEnumeratedLiteral literal; literal.common().value(101 + i); literal.detail().name(i == 0 ? "LOW" : "HIGH"); enumeration.literal_seq().push_back(literal); }
    xt::CompleteTypeObject enum_object; enum_object.enumerated_type(enumeration);
    const auto enum_ids = record(registry, directory, "Level", wrap(enum_object));
    struct Parameter { std::string name; xt::TypeIdentifier type; xt::AnnotationParameterValue value; };
    std::vector<Parameter> values;
    auto add = [&](const std::string& name, xt::TypeIdentifier type, xt::AnnotationParameterValue value) { values.push_back({name, type, value}); save(directory + "/value-" + name + ".bin", encode(value)); };
    xt::AnnotationParameterValue value;
    value.boolean_value(true); add("enabled", primitive(xt::TK_BOOLEAN), value);
    value.byte_value(251); add("octet", primitive(xt::TK_BYTE), value);
    value.int8_value(-8); add("i8", primitive(xt::TK_INT8), value);
    value.uint8_value(250); add("u8", primitive(xt::TK_UINT8), value);
    value.int16_value(-1234); add("i16", primitive(xt::TK_INT16), value);
    value.uint_16_value(60000); add("u16", primitive(xt::TK_UINT16), value);
    value.int32_value(-123456); add("i32", primitive(xt::TK_INT32), value);
    value.uint32_value(4000000000u); add("u32", primitive(xt::TK_UINT32), value);
    value.int64_value(-1234567890123LL); add("i64", primitive(xt::TK_INT64), value);
    value.uint64_value(123456789012345ULL); add("u64", primitive(xt::TK_UINT64), value);
    value.float32_value(1.25f); add("f32", primitive(xt::TK_FLOAT32), value);
    value.float64_value(-2.5); add("f64", primitive(xt::TK_FLOAT64), value);
    value.float128_value(3.125L); add("f128", primitive(xt::TK_FLOAT128), value);
    value.char_value('Z'); add("char", primitive(xt::TK_CHAR8), value);
    value.wchar_value(L'\u03a9'); add("wchar", primitive(xt::TK_CHAR16), value);
    value.string8_value("metadata"); add("label", stringId(false), value);
    value.string16_value(L"\u5149\u03a9"); add("wide", stringId(true), value);
    value.enumerated_value(101); add("level", completeId(enum_ids), value);
    xt::CompleteAnnotationType annotation; annotation.header().annotation_name("anno::Limits");
    for (const auto& item : values) {
        xt::CompleteAnnotationParameter parameter; parameter.common().member_type_id(item.type);
        parameter.name(item.name); parameter.default_value(item.value);
        xt::TypeObjectUtils::add_complete_annotation_parameter(annotation.member_seq(), parameter);
    }
    xt::CompleteTypeObject annotation_object; annotation_object.annotation_type(annotation);
    const auto ids = record(registry, directory, "Limits", wrap(annotation_object));
    const auto custom = application(completeId(ids));
    xt::CompleteStructType structure; structure.struct_flags(xt::IS_FINAL); structure.header().detail(detail("anno::Annotated", custom));
    xt::CompleteStructMember member; member.common().member_id(0); member.common().member_flags(1); member.common().member_type_id(primitive(xt::TK_UINT32));
    member.detail().name("id"); member.detail().ann_builtin(memberAnnotations()); member.detail().ann_custom(custom); structure.member_seq().push_back(member);
    xt::CompleteTypeObject struct_object; struct_object.struct_type(structure); record(registry, directory, "Annotated", wrap(struct_object));
    xt::CompleteAliasType alias; alias.header().detail(detail("anno::Count", custom)); alias.body().common().related_type(primitive(xt::TK_UINT32));
    alias.body().ann_builtin(memberAnnotations()); alias.body().ann_custom(custom);
    xt::CompleteTypeObject alias_object; alias_object.alias_type(alias); record(registry, directory, "Count", wrap(alias_object));
    xt::CompleteUnionType union_type; union_type.union_flags(xt::IS_MUTABLE); union_type.header().detail(detail("anno::Choice", custom));
    union_type.discriminator().common().member_flags(1); union_type.discriminator().common().type_id(primitive(xt::TK_INT32));
    union_type.discriminator().ann_builtin(detail("unused", {}).ann_builtin()); union_type.discriminator().ann_custom(custom);
    xt::CompleteUnionMember union_member; union_member.common().member_id(0); union_member.common().member_flags(1);
    union_member.common().type_id(primitive(xt::TK_UINT32)); union_member.common().label_seq({10, 20});
    union_member.detail().name("selected"); union_member.detail().ann_builtin(memberAnnotations()); union_member.detail().ann_custom(custom); union_type.member_seq().push_back(union_member);
    xt::CompleteTypeObject union_object; union_object.union_type(union_type); record(registry, directory, "Choice", wrap(union_object));
}
