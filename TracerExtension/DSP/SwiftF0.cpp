#include "SwiftF0.hpp"

#include <algorithm>
#include <cmath>
#include <complex>
#include <cstdint>

#include "SwiftF0Weights.hpp"

namespace swiftf0 {
namespace {

constexpr int kBands = 128;
constexpr float kSilence = 1.0e-3f;

// Channels of frequency bands over time.
struct Map {
    int channels = 0, bands = 0, hops = 0;
    std::vector<float> values;

    Map(int c, int b, int h) : channels(c), bands(b), hops(h), values((size_t)c * (size_t)b * (size_t)h, 0.0f) {}
    float* row(int c, int b) { return values.data() + ((size_t)c * (size_t)bands + (size_t)b) * (size_t)hops; }
    const float* row(int c, int b) const {
        return values.data() + ((size_t)c * (size_t)bands + (size_t)b) * (size_t)hops;
    }
};

// `above` and `below` are how many bands of zeros go before the first and after the last.
template <int Out, int High, int Wide, int Step>
Map convolve(const Map& in, const float* weights, const float* bias, int above, int below) {
    Map out(Out, in.bands + above + below - (High - 1) * Step, in.hops);
    for (int o = 0; o < Out; ++o) {
        for (int b = 0; b < out.bands; ++b) {
            float* sum = out.row(o, b);
            std::fill(sum, sum + in.hops, bias[o]);
            for (int i = 0; i < in.channels; ++i) {
                for (int k = 0; k < High; ++k) {
                    const int from = b - above + k * Step;
                    if (from < 0 || from >= in.bands) {
                        continue;
                    }
                    const float* source = in.row(i, from);
                    for (int w = 0; w < Wide; ++w) {
                        const float weight = weights[((o * in.channels + i) * High + k) * Wide + w];
                        const int shift = w - Wide / 2;
                        for (int t = std::max(0, -shift); t < in.hops - std::max(0, shift); ++t) {
                            sum[t] += weight * source[t + shift];
                        }
                    }
                }
            }
        }
    }
    return out;
}

Map relu(Map map) {
    for (float& v : map.values) {
        v = std::max(0.0f, v);
    }
    return map;
}

// Two convolutions whose result is added to what went in.
template <int High, int Wide, int Step>
Map block(const Map& in, const float* weightsA, const float* biasA, const float* weightsB, const float* biasB) {
    constexpr int pad = (High - 1) / 2 * Step;
    const Map middle = relu(convolve<12, High, Wide, Step>(in, weightsA, biasA, pad, pad));
    Map out = convolve<12, High, Wide, Step>(middle, weightsB, biasB, pad, pad);
    for (size_t i = 0; i < out.values.size(); ++i) {
        out.values[i] += in.values[i];
    }
    return relu(std::move(out));
}

Map lowest(const Map& in, int bands) {
    Map out(in.channels, bands, in.hops);
    for (int c = 0; c < in.channels; ++c) {
        std::copy(in.row(c, 0), in.row(c, 0) + (size_t)bands * (size_t)in.hops, out.row(c, 0));
    }
    return out;
}

// How sure it is there's a voice, from the strongest band of each channel
// and the overall level.
Map voiced(const Map& strengths, const Map& input) {
    Map summary(strengths.channels + 1, 1, input.hops);
    for (int c = 0; c < strengths.channels; ++c) {
        float* strongest = summary.row(c, 0);
        std::copy(strengths.row(c, 0), strengths.row(c, 0) + input.hops, strongest);
        for (int b = 1; b < strengths.bands; ++b) {
            for (int t = 0; t < input.hops; ++t) {
                strongest[t] = std::max(strongest[t], strengths.row(c, b)[t]);
            }
        }
    }
    float* mean = summary.row(strengths.channels, 0);
    for (int c = 0; c < input.channels; ++c) {
        for (int b = 0; b < input.bands; ++b) {
            for (int t = 0; t < input.hops; ++t) {
                mean[t] += input.row(c, b)[t] / (float)(input.channels * input.bands);
            }
        }
    }
    const Map first = relu(convolve<16, 1, 3, 1>(summary, kVoiced1Weights, kVoiced1Bias, 0, 0));
    return convolve<1, 1, 1, 1>(first, kVoiced2Weights, kVoiced2Bias, 0, 0);
}

// The best band and its neighbours, weighed by how well they score.
float pitchAt(const Map& scores, int t) {
    int best = 0;
    for (int b = 1; b < scores.bands; ++b) {
        best = scores.row(0, b)[t] > scores.row(0, best)[t] ? b : best;
    }
    double sum = 0.0, weights = 0.0;
    for (int b = std::max(0, best - 1); b <= std::min(scores.bands - 1, best + 1); ++b) {
        const double weight = std::exp((double)scores.row(0, b)[t] - (double)scores.row(0, best)[t]);
        sum += weight * (double)kLogFrequencies[b];
        weights += weight;
    }
    return (float)(69.0 + 12.0 * std::log2(std::exp(sum / weights) / 440.0));
}

// An in-place FFT; the size is a power of two.
void fourier(std::vector<std::complex<float>>& x) {
    const size_t n = x.size();
    for (size_t i = 1, j = 0; i < n; ++i) {
        size_t bit = n >> 1;
        for (; j & bit; bit >>= 1) {
            j ^= bit;
        }
        j ^= bit;
        if (i < j) {
            std::swap(x[i], x[j]);
        }
    }
    for (size_t length = 2; length <= n; length *= 2) {
        const std::complex<double> step = std::polar(1.0, -2.0 * M_PI / (double)length);
        std::complex<double> turn = 1.0;
        for (size_t k = 0; k < length / 2; ++k, turn *= step) {
            const std::complex<float> w((float)turn.real(), (float)turn.imag());
            for (size_t i = k; i < n; i += length) {
                const std::complex<float> a = x[i], b = x[i + length / 2];
                const std::complex<float> c(b.real() * w.real() - b.imag() * w.imag(),
                                            b.real() * w.imag() + b.imag() * w.real());
                x[i] = a + c;
                x[i + length / 2] = a - c;
            }
        }
    }
}

Map spectra(const std::vector<float>& audio, int hops) {
    Map out(3, kBands, hops);
    const auto fill = [&](int channel, int window, const auto& filters) {
        std::vector<std::complex<float>> buffer((size_t)window);
        std::vector<float> magnitude((size_t)window / 2 + 1);
        for (int t = 0; t < hops; ++t) {
            for (int i = 0; i < window; ++i) {
                const int64_t index = (int64_t)t * kHop - window / 2 + i;
                const float sample = index >= 0 && index < (int64_t)audio.size() ? audio[(size_t)index] : 0.0f;
                buffer[(size_t)i] = sample * (float)(0.5 - 0.5 * std::cos(2.0 * M_PI * i / window));
            }
            fourier(buffer);
            for (size_t bin = 0; bin < magnitude.size(); ++bin) {
                magnitude[bin] = std::abs(buffer[bin]);
            }
            for (const FilterValue& filter : filters) {
                out.row(channel, filter.band)[t] += filter.value * magnitude[(size_t)filter.bin];
            }
            for (int band = 0; band < kBands; ++band) {
                float& value = out.row(channel, band)[t];
                value = std::log(value + 1.0e-8f);
            }
        }
    };
    fill(0, 1024, kFilters1024);
    fill(1, 2048, kFilters2048);
    fill(2, 512, kFilters512);
    return out;
}

}  // namespace

std::vector<Reading> read(const std::vector<float>& audio) {
    const int hops = std::max(1, (int)(audio.size() / kHop));
    const Map input = spectra(audio, hops);
    Map x = input;
    x = relu(convolve<12, 3, 3, 1>(x, kFirstWeights, kFirstBias, 1, 1));
    x = block<7, 3, 1>(x, kBlock1AWeights, kBlock1ABias, kBlock1BWeights, kBlock1BBias);
    x = block<7, 1, 17>(x, kBlock2AWeights, kBlock2ABias, kBlock2BWeights, kBlock2BBias);
    x = block<5, 1, 27>(x, kBlock3AWeights, kBlock3ABias, kBlock3BWeights, kBlock3BBias);
    x = block<3, 1, 40>(x, kBlock4AWeights, kBlock4ABias, kBlock4BWeights, kBlock4BBias);
    x = block<3, 1, 48>(x, kBlock5AWeights, kBlock5ABias, kBlock5BWeights, kBlock5BBias);
    x = block<7, 3, 2>(x, kBlock6AWeights, kBlock6ABias, kBlock6BWeights, kBlock6BBias);
    x = lowest(x, 96);
    x = relu(convolve<4, 3, 3, 1>(x, kNarrowWeights, kNarrowBias, 1, 0));
    const Map scores = convolve<1, 1, 1, 1>(x, kPitchWeights, kPitchBias, 0, 0);
    const Map voicing = voiced(convolve<4, 5, 1, 1>(x, kLoudestWeights, kLoudestBias, 2, 2), input);

    std::vector<Reading> readings((size_t)hops);
    for (int t = 0; t < hops; ++t) {
        readings[(size_t)t].pitch = pitchAt(scores, t);
        const auto first = audio.begin() + std::min<int64_t>((int64_t)audio.size(), (int64_t)t * kHop);
        const auto last = audio.begin() + std::min<int64_t>((int64_t)audio.size(), (int64_t)(t + 1) * kHop);
        const bool silent = std::all_of(first, last, [](float s) { return std::fabs(s) < kSilence; });
        readings[(size_t)t].confidence = silent ? 0.0f : 1.0f / (1.0f + std::exp(-voicing.row(0, 0)[t]));
    }
    return readings;
}

}  // namespace swiftf0
