// Independent Fast-CDR 2.5 serialization through its public C++ API.
#include <fastcdr/Cdr.h>
#include <fastcdr/FastBuffer.h>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <map>
#include <string>
#include <vector>

struct Cell { int32_t value; std::string label; };
enum class Color : int32_t { RED, GREEN, BLUE };
struct Flat { uint8_t flag; uint64_t fixed; std::array<int16_t, 3> shorts; std::vector<uint64_t> values; float marker; };

namespace eprosima { namespace fastcdr {
template<> void serialize(Cdr& cdr, const Cell& value) {
    Cdr::state state(cdr);
    cdr.begin_serialize_type(state, cdr.get_cdr_version() == CdrVersion::XCDRv2 ? PLAIN_CDR2 : PLAIN_CDR);
    cdr << MemberId(0) << value.value << MemberId(1) << value.label;
    cdr.end_serialize_type(state);
}
template<> void serialize(Cdr& cdr, const Flat& value) {
    Cdr::state state(cdr);
    cdr.begin_serialize_type(state, cdr.get_cdr_version() == CdrVersion::XCDRv2 ? PLAIN_CDR2 : PLAIN_CDR);
    cdr << MemberId(0) << value.flag << MemberId(1) << value.fixed
        << MemberId(2) << value.shorts << MemberId(3) << value.values << MemberId(4) << value.marker;
    cdr.end_serialize_type(state);
}
}}

template<typename T> void save(const char* dir, const char* name, const T& value) {
    using namespace eprosima::fastcdr;
    for (int version = 1; version <= 2; ++version) for (int be = 0; be < 2; ++be) {
        char bytes[4096]{};
        FastBuffer buffer(bytes, sizeof(bytes));
        Cdr cdr(buffer, be ? Cdr::BIG_ENDIANNESS : Cdr::LITTLE_ENDIANNESS,
                version == 2 ? CdrVersion::XCDRv2 : CdrVersion::XCDRv1);
        cdr.serialize(value);
        char path[1024];
        std::snprintf(path, sizeof(path), "%s/fastcdr_%s.v%d.%s.bin", dir, name, version, be ? "be" : "le");
        FILE* file = std::fopen(path, "wb");
        if (!file || std::fwrite(bytes, 1, cdr.get_serialized_data_length(), file) != cdr.get_serialized_data_length()) std::exit(1);
        if (std::fclose(file)) std::exit(1);
    }
}

int main(int argc, char** argv) {
    if (argc != 2) return 1;
    const std::vector<uint64_t> wide{0x1122334455667788ULL, 0x9988776655443322ULL};
    save(argv[1], "flat", Flat{0xab, wide[0], {-5, 123, 7}, wide, 1.5f});
    save(argv[1], "flat_empty", Flat{0xab, wide[0], {-5, 123, 7}, {}, 1.5f});
    save(argv[1], "bools", std::vector<bool>{true, false, true});
    save(argv[1], "shorts", std::vector<int16_t>{-5, 123});
    save(argv[1], "floats", std::vector<float>{1.5f, -2.25f});
    save(argv[1], "doubles", std::vector<double>{1.5, -2.25});
    save(argv[1], "quads", std::vector<long double>{1.5L, -2.25L});
    save(argv[1], "strings", std::vector<std::string>{"one", "xy"});
    save(argv[1], "cells", std::vector<Cell>{{7, "cell"}, {9, "x"}});
    save(argv[1], "nested", std::vector<std::vector<int32_t>>{{1, -2, 3}, {}});
    save(argv[1], "pairs", std::vector<std::array<uint32_t, 2>>{{{10, 11}}, {{12, 13}}});
    save(argv[1], "map_primitive", std::map<uint32_t, uint64_t>{{1, wide[0]}, {2, wide[1]}});
    save(argv[1], "map_string_sequence", std::map<std::string, std::vector<uint64_t>>{{"alpha", wide}, {"beta", {}}});
    // Keep this vendor output separately: primitive mapped values omit the
    // delimiter even when keys are strings. It differs from the OMG Entry
    // sequence mapping and is not used as the normative XCDR2 map oracle.
    save(argv[1], "map_string_primitive_vendor", std::map<std::string, uint32_t>{{"alpha", 1}, {"beta", 2}});
    save(argv[1], "colors_vendor", std::vector<Color>{Color::RED, Color::BLUE});
    return 0;
}
