#pragma once
#include <fastcdr/Cdr.h>
#include <map>
#include <string>
#include <vector>

enum class ProfileColor : uint32_t { RED, GREEN, BLUE };
struct ProfileSample {
    uint32_t id = 42;
    std::vector<ProfileColor> colors{ProfileColor::RED, ProfileColor::BLUE};
    std::map<std::string, uint32_t> attrs{{"alpha", 1}, {"beta", 2}};
    uint32_t tail = 99;
    bool mutable_type = false;
};
struct MapMember { const std::map<std::string, uint32_t>& value; };

namespace eprosima { namespace fastcdr {
template<> inline void serialize(Cdr& cdr, const MapMember& value) {
    cdr.serialize(value.value);
    // Fast-CDR 2.5 leaves the last string key's size hint behind. End the
    // opaque map field with an empty final-type boundary (zero wire bytes)
    // so its containing member uses its actual byte length.
    Cdr::state boundary(cdr);
    cdr.begin_serialize_type(boundary, cdr.get_cdr_version() == CdrVersion::XCDRv2 ? PLAIN_CDR2 : PLAIN_CDR);
    cdr.end_serialize_type(boundary);
}
template<> inline void serialize(Cdr& cdr, const ProfileSample& value) {
    Cdr::state state(cdr);
    cdr.begin_serialize_type(state, cdr.get_cdr_version() == CdrVersion::XCDRv2 ?
            (value.mutable_type ? PL_CDR2 : PLAIN_CDR2) : PLAIN_CDR);
    cdr << MemberId(0) << value.id << MemberId(1) << value.colors;
    if (value.mutable_type && cdr.get_cdr_version() == CdrVersion::XCDRv2)
        cdr.serialize_member(MemberId(2), MapMember{value.attrs}, Cdr::LONG_HEADER);
    else cdr << MemberId(2) << value.attrs;
    cdr << MemberId(3) << value.tail;
    cdr.end_serialize_type(state);
}
template<> inline void deserialize(Cdr& cdr, ProfileSample& value) {
    cdr.deserialize_type(cdr.get_cdr_version() == CdrVersion::XCDRv2 ?
            (value.mutable_type ? PL_CDR2 : PLAIN_CDR2) : PLAIN_CDR,
            [&value](Cdr& stream, const MemberId& member) {
        switch (member.id) {
            case 0: stream >> value.id; return true;
            case 1: stream >> value.colors; return true;
            case 2: stream >> value.attrs; return true;
            case 3: stream >> value.tail; return true;
            default: return false;
        }
    });
}
}}

inline bool valid(const ProfileSample& value) {
    if (value.id != 42 || value.tail != 99) return false;
    if (value.colors.empty()) return value.attrs.empty();
    return value.colors == std::vector<ProfileColor>{ProfileColor::RED, ProfileColor::BLUE} &&
        value.attrs == std::map<std::string, uint32_t>{{"alpha", 1}, {"beta", 2}};
}
