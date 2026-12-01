#pragma once
#include <cstdint>
#include <cstddef>
#include <chrono>
#include <stdexcept>
#include <string>
#include <vector>
struct FrameView { uint64_t seq{}, sent_ns{}; const uint8_t* data{}; size_t size{}; };
struct Options { std::string role; uint32_t domain; uint64_t count; size_t bytes; bool reliable; bool batched; };
inline uint64_t nowNs() {
    return std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now().time_since_epoch()).count();
}
inline std::vector<uint8_t> pattern(size_t size) {
    std::vector<uint8_t> bytes(size);
    for (size_t i=0;i<size;++i) bytes[i]=uint8_t(i*131+17);
    return bytes;
}
class Engine {
public:
    virtual ~Engine() = default;
    virtual bool matched() = 0;
    virtual void write(FrameView frame) = 0;
    virtual bool take(FrameView& frame) = 0;
    virtual void flush() = 0;
    virtual bool acknowledgments() = 0;
};
Engine* createEngine(const Options&);
const char* engineName();
