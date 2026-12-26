#pragma once

#include <vector>

/*
 SwiftF0

 A second pitch detector, to check the first one's octaves. It's a small
 neural network by Lars Nieradzik (MIT License, see SwiftF0Weights.hpp) that
 was trained on speech and singing, so it goes wrong in other places than
 YIN does. It's less exact than Tracer's own tracker, which is why it only
 gives a second opinion.

 It looks at three spectra of the sound (32, 64 and 128 ms windows), each
 summed into 128 bands on a log scale, through 16 small convolutions.
 This runs the network from the swift-f0 package, version 0.3.0, and gives
 the same numbers.

 Allocates; main or background thread only.
 */
namespace swiftf0 {

constexpr double kSampleRate = 16000.0;
constexpr int kHop = 256;
// How many hops either side can change a hop's reading.
constexpr int kContextHops = 11;

struct Reading {
    float pitch = 0.0f;       // fractional MIDI note
    float confidence = 0.0f;  // 0...1; over 0.5 is a voice
};

// Reads mono audio at kSampleRate. Reading k is centred on sample k * kHop.
std::vector<Reading> read(const std::vector<float>& audio);

}  // namespace swiftf0
