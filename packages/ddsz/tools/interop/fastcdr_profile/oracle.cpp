#include "sample.hpp"
#include <array>
#include <cstdio>
#include <cstdlib>

template<typename T> void save(const char* directory, const char* name, const T& value, bool only_v2 = false) {
    using namespace eprosima::fastcdr;
    for (int version = only_v2 ? 2 : 1; version <= 2; ++version) for (int be = 0; be < 2; ++be) {
        char bytes[4096]{};
        FastBuffer buffer(bytes, sizeof(bytes));
        Cdr cdr(buffer, be ? Cdr::BIG_ENDIANNESS : Cdr::LITTLE_ENDIANNESS,
                version == 2 ? CdrVersion::XCDRv2 : CdrVersion::XCDRv1);
        cdr.serialize(value);
        char path[1024];
        std::snprintf(path, sizeof(path), "%s/%s.v%d.%s.bin", directory, name, version, be ? "be" : "le");
        FILE* file = std::fopen(path, "wb");
        if (!file || std::fwrite(bytes, 1, cdr.get_serialized_data_length(), file) != cdr.get_serialized_data_length()) std::exit(1);
        std::fclose(file);
    }
}
int main(int argc, char** argv) {
    if (argc != 2) return 1;
    ProfileSample sample;
    save(argv[1], "profile", sample);
    sample.colors.clear(); sample.attrs.clear();
    save(argv[1], "profile_empty", sample);
    sample = ProfileSample{}; sample.mutable_type = true;
    save(argv[1], "profile_mutable", sample, true);
    sample.colors.clear(); sample.attrs.clear();
    save(argv[1], "profile_mutable_empty", sample, true);
    save(argv[1], "enum_array", std::array<ProfileColor, 2>{ProfileColor::RED, ProfileColor::BLUE});
    save(argv[1], "bitmask_holder", std::vector<uint16_t>{1, 2});
}
