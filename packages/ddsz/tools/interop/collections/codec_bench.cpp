// Same uint32 + sequence<uint64> + uint32 sample as codec_bench.zig.
#include <fastcdr/Cdr.h>
#include <fastcdr/FastBuffer.h>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

int main(int argc, char** argv) {
    using namespace eprosima::fastcdr;
    const char* mode = argc > 1 ? argv[1] : "encode";
    const uint64_t iterations = argc > 2 ? std::strtoull(argv[2], nullptr, 10) : 1000000;
    const size_t count = argc > 3 ? std::strtoull(argv[3], nullptr, 10) : 128;
    std::vector<uint64_t> values(count);
    for (size_t i = 0; i < count; ++i) values[i] = i + 1;
    std::vector<char> bytes(count * 8 + 32);
    FastBuffer buffer(bytes.data(), bytes.size());
    Cdr cdr(buffer, Cdr::LITTLE_ENDIANNESS, CdrVersion::XCDRv2);
    cdr << uint32_t(42) << values << uint32_t(99);
    const size_t size = cdr.get_serialized_data_length();
    if (std::strcmp(mode, "dump") == 0) {
        for (size_t i = 0; i < size; ++i) std::printf("%02x", static_cast<unsigned char>(bytes[i]));
        std::printf("\n");
        return 0;
    }
    uint64_t checksum = 0;
    const auto start = std::chrono::steady_clock::now();
    for (uint64_t i = 0; i < iterations; ++i) {
        cdr.reset();
        if (std::strcmp(mode, "encode") == 0) {
            cdr << static_cast<uint32_t>(i) << values << uint32_t(99);
            asm volatile("" : : "g"(bytes.data()) : "memory");
            checksum += cdr.get_serialized_data_length();
        } else if (std::strcmp(mode, "decode") == 0) {
            uint32_t prefix{}, tail{};
            std::vector<uint64_t> decoded; // Fresh owned allocation, like decodeAlloc.
            cdr >> prefix >> decoded >> tail;
            asm volatile("" : : "g"(decoded.data()) : "memory");
            checksum += tail;
        } else return 1;
    }
    const auto elapsed = std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now() - start).count();
    std::printf("fastcdr mode=%s count=%zu bytes=%zu iterations=%llu ns_per_sample=%.2f checksum=%llu\n",
            mode, count, size, static_cast<unsigned long long>(iterations),
            double(elapsed) / double(iterations), static_cast<unsigned long long>(checksum));
}
