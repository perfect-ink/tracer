#pragma once

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <limits>
#include <vector>

#include "MidiMath.hpp"
#include "YinPitchDetector.hpp"

/*
 PitchTrack

 Offline pitch tracking and note finding for audio that already exists (an
 imported file, or a take once recording stops). It can look at the whole
 take, so it does what a live hop-by-hop tracker can't:

 1. Several guesses per hop. YIN keeps every dip in its difference function
    (the true period, its double, half of it), and a Viterbi search picks
    the cheapest line through them. A jump costs more the further it goes,
    so a few hops a stray octave away can't win. This is the idea behind
    pYIN, without its probability tables.
 2. Two passes. The first finds the singer's range; the second makes
    guesses well outside it expensive, which settles the close calls
    between a note and its octave.
 3. Notes split on level as well as pitch: a dip of 6 dB or more between
    two louder stretches starts a new note, so a repeated note sung legato
    separates.
 4. Unpitched sound stays unvoiced: quiet hops, weakly periodic hops (by the
    Sensitivity setting) and noisy hops with many zero crossings, such as
    breaths and "s", all cost more as pitched.
 5. Vibrato and scoops don't make extra notes. A note changes only when the
    pitch, averaged over about one vibrato cycle, stays more than 0.65
    semitones from it for 40 ms. A fragment under 90 ms joins its
    neighbour, and so do two pieces less than half a semitone apart. A note's pitch is the median of its middle half, so the
    scoop in and the fall-off don't pull it.

 Analysis runs at about 22-24 kHz (the input is low-passed and decimated),
 so a 1024-sample window reaches down to 55 Hz at the same cost as before.

 Allocates; main or background thread only, never the render thread.
 */
namespace pitchtrack {

struct Options {
    float gateThresholdDb = -40.0f;
    float sensitivity = 0.5f;  // YIN confidence needed to count as pitched
    int lowestNote = 0;        // outside this MIDI range counts as unvoiced
    int highestNote = 127;
};

struct Note {
    int64_t firstSlot;  // hop slots, inclusive
    int64_t lastSlot;
    double pitch;       // median sung pitch of the middle half, fractional MIDI
    float levelDb;      // loudest hop
};

class Tracker {
public:
    static constexpr int kWindow = 1024;
    static constexpr int kMaxCandidates = 5;
    static constexpr double kVoicingSwitchCost = 0.6;
    static constexpr double kUnvoicedCost = 1.0;
    static constexpr double kOutOfRangeCost = 3.0;
    static constexpr double kRangeMargin = 7.0;   // semitones past the singer's 10th/90th percentile
    static constexpr double kSameNote = 0.5;      // neighbours closer than this, in semitones, are one note
    static constexpr double kNoisyCrossings = 0.3;  // zero crossings per sample at the analysis rate

    /*
     Tracks `count` samples at `sampleRate`, one slot per `hop` samples. Slot
     s is centred on sample s * hop.
     */
    void analyze(const float* samples, int64_t count, double sampleRate, int hop, const Options& options) {
        mHopSeconds = (double)hop / sampleRate;
        const int64_t slots = std::max<int64_t>(0, (count + hop - 1) / hop);
        mPitch.assign((size_t)slots, 0.0f);
        mLevelDb.assign((size_t)slots, -120.0f);
        if (slots == 0) {
            return;
        }

        int factor = 1;
        while (factor < 4 && sampleRate / (factor * 2) >= 20000.0 && hop % (factor * 2) == 0) {
            factor *= 2;
        }
        const double rate = sampleRate / factor;
        const std::vector<float> decimated = decimate(samples, count, sampleRate, factor);

        YinPitchDetector detector;
        detector.prepare(rate, kWindow);
        std::vector<Hop> hops((size_t)slots);
        std::vector<float> window((size_t)kWindow);
        const double ceiling = std::max(0.05, 1.0 - (double)options.sensitivity);
        for (int64_t s = 0; s < slots; ++s) {
            const int64_t center = s * hop / factor;
            for (int i = 0; i < kWindow; ++i) {
                const int64_t index = center - kWindow / 2 + i;
                window[(size_t)i] = index >= 0 && index < (int64_t)decimated.size() ? decimated[(size_t)index] : 0.0f;
            }
            Hop& h = hops[(size_t)s];
            // Level and zero crossings over the middle half: about 21 ms.
            const float* middle = window.data() + kWindow / 4;
            double sumSquares = 0.0;
            int crossings = 0;
            for (int i = 0; i < kWindow / 2; ++i) {
                sumSquares += (double)middle[i] * middle[i];
                if (i > 0 && (middle[i] >= 0.0f) != (middle[i - 1] >= 0.0f)) {
                    ++crossings;
                }
            }
            h.levelDb = amplitudeToDecibels((float)std::sqrt(sumSquares / (kWindow / 2)));
            h.noisy = (double)crossings / (kWindow / 2) > kNoisyCrossings;
            mLevelDb[(size_t)s] = h.levelDb;

            PitchCandidate found[16];
            const int n = detector.candidates(window.data(), found, 16);
            // Keep the most periodic few, then put them back in period order.
            // A multiple of the period dips as deep as the period itself, so
            // among equals the shorter period wins.
            for (int i = 0; i < n; ++i) {
                found[i].dip += 0.03 * i;
            }
            std::sort(found, found + n, [](const PitchCandidate& a, const PitchCandidate& b) { return a.dip < b.dip; });
            const int kept = std::min(n, kMaxCandidates);
            std::sort(found, found + kept, [](const PitchCandidate& a, const PitchCandidate& b) {
                return a.frequencyHz > b.frequencyHz;
            });
            for (int i = 0; i < kept; ++i) {
                const double pitch = frequencyToMidiNoteFloat(found[i].frequencyHz);
                if (pitch < options.lowestNote - 0.5 || pitch > options.highestNote + 0.5) {
                    continue;
                }
                double cost = found[i].dip / ceiling + 0.08 * h.count;
                if (h.levelDb < options.gateThresholdDb) {
                    cost += 5.0;
                }
                if (h.noisy) {
                    cost += 1.5;
                }
                h.pitch[(size_t)h.count] = pitch;
                h.cost[(size_t)h.count] = cost;
                ++h.count;
            }
        }

        // Pass 1, then again with the singer's range known.
        viterbi(hops, -1e9, 1e9);
        std::vector<float> voiced;
        for (float p : mPitch) {
            if (p > 0.0f) {
                voiced.push_back(p);
            }
        }
        if ((double)voiced.size() * mHopSeconds >= 0.5) {
            std::sort(voiced.begin(), voiced.end());
            const double low = voiced[voiced.size() / 10] - kRangeMargin;
            const double high = voiced[voiced.size() * 9 / 10] + kRangeMargin;
            viterbi(hops, low, high);
        }
    }

    // One value per slot: fractional MIDI note, 0 where unvoiced.
    const std::vector<float>& pitch() const { return mPitch; }
    const std::vector<float>& levelDb() const { return mLevelDb; }

    // The notes in the tracked pitch, in time order.
    std::vector<Note> notes() const {
        std::vector<Note> result;
        const int64_t slots = (int64_t)mPitch.size();
        int64_t s = 0;
        while (s < slots) {
            if (mPitch[(size_t)s] <= 0.0f) {
                ++s;
                continue;
            }
            int64_t end = s;
            while (end + 1 < slots && mPitch[(size_t)end + 1] > 0.0f) {
                ++end;
            }
            for (auto [from, to] : splitOnDips(s, end)) {
                splitOnPitch(from, to, result);
            }
            s = end + 1;
        }
        return result;
    }

private:
    struct Hop {
        std::array<double, kMaxCandidates> pitch{};
        std::array<double, kMaxCandidates> cost{};
        int count = 0;
        float levelDb = -120.0f;
        bool noisy = false;
    };

    static std::vector<float> decimate(const float* samples, int64_t count, double sampleRate, int factor) {
        if (factor == 1) {
            return std::vector<float>(samples, samples + count);
        }
        // Two RBJ low-pass stages below the new Nyquist, then keep every factor-th sample.
        std::vector<float> filtered(samples, samples + count);
        const double cutoff = 0.4 * sampleRate / factor;
        for (int stage = 0; stage < 2; ++stage) {
            const double w = 2.0 * M_PI * cutoff / sampleRate;
            const double alpha = std::sin(w) / (2.0 * M_SQRT1_2);
            const double cosW = std::cos(w);
            const double a0 = 1.0 + alpha;
            const double b0 = (1.0 - cosW) / 2.0 / a0, b1 = (1.0 - cosW) / a0, b2 = b0;
            const double a1 = -2.0 * cosW / a0, a2 = (1.0 - alpha) / a0;
            double x1 = 0, x2 = 0, y1 = 0, y2 = 0;
            for (float& sample : filtered) {
                const double x = sample;
                const double y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2;
                x2 = x1;
                x1 = x;
                y2 = y1;
                y1 = y;
                sample = (float)y;
            }
        }
        std::vector<float> out((size_t)((count + factor - 1) / factor));
        for (size_t i = 0; i < out.size(); ++i) {
            out[i] = filtered[i * (size_t)factor];
        }
        return out;
    }

    // A pitch jump costs more the further it goes: a semitone is cheap, an octave isn't.
    static double jumpCost(double from, double to) {
        const double jump = std::fabs(to - from);
        return 0.05 * jump + 0.004 * jump * jump;
    }

    // Cheapest path through every hop's guesses or unvoiced; fills mPitch.
    void viterbi(const std::vector<Hop>& hops, double low, double high) {
        constexpr int kStates = kMaxCandidates + 1;  // the last state is unvoiced
        constexpr int kUnvoiced = kMaxCandidates;
        const double infinity = std::numeric_limits<double>::infinity();
        const size_t slots = hops.size();
        std::vector<std::array<int8_t, kStates>> from(slots);
        std::array<double, kStates> total{};

        auto emission = [&](const Hop& h, int state) {
            if (state == kUnvoiced) {
                return kUnvoicedCost;
            }
            if (state >= h.count) {
                return infinity;
            }
            const double p = h.pitch[(size_t)state];
            return h.cost[(size_t)state] + (p < low || p > high ? kOutOfRangeCost : 0.0);
        };

        for (int j = 0; j < kStates; ++j) {
            total[(size_t)j] = emission(hops[0], j);
        }
        for (size_t s = 1; s < slots; ++s) {
            const Hop& previous = hops[s - 1];
            const Hop& current = hops[s];
            std::array<double, kStates> next{};
            for (int j = 0; j < kStates; ++j) {
                const double cost = emission(current, j);
                if (cost == infinity) {
                    next[(size_t)j] = infinity;
                    from[s][(size_t)j] = kUnvoiced;
                    continue;
                }
                double best = infinity;
                int bestFrom = kUnvoiced;
                for (int i = 0; i < kStates; ++i) {
                    if (total[(size_t)i] == infinity) {
                        continue;
                    }
                    double step = 0.0;
                    if ((i == kUnvoiced) != (j == kUnvoiced)) {
                        step = kVoicingSwitchCost;
                    } else if (i != kUnvoiced) {
                        step = jumpCost(previous.pitch[(size_t)i], current.pitch[(size_t)j]);
                    }
                    if (total[(size_t)i] + step < best) {
                        best = total[(size_t)i] + step;
                        bestFrom = i;
                    }
                }
                next[(size_t)j] = best + cost;
                from[s][(size_t)j] = (int8_t)bestFrom;
            }
            total = next;
        }

        int state = (int)(std::min_element(total.begin(), total.end()) - total.begin());
        for (size_t s = slots; s-- > 0;) {
            mPitch[s] = state == kUnvoiced ? 0.0f : (float)hops[s].pitch[(size_t)state];
            if (s > 0) {
                state = from[s][(size_t)state];
            }
        }
    }

    int64_t slotsFor(double seconds) const { return std::max<int64_t>(1, std::llround(seconds / mHopSeconds)); }

    // Splits a voiced run where the level dips 6 dB or more below the
    // loudest point within 60 ms on both sides.
    std::vector<std::pair<int64_t, int64_t>> splitOnDips(int64_t first, int64_t last) const {
        std::vector<std::pair<int64_t, int64_t>> parts;
        const int64_t reach = slotsFor(0.06);
        const int64_t shortest = slotsFor(0.06);
        int64_t start = first;
        for (int64_t s = first + 1; s < last; ++s) {
            const float level = mLevelDb[(size_t)s];
            if (level > mLevelDb[(size_t)s - 1] || level > mLevelDb[(size_t)s + 1]) {
                continue;
            }
            float left = level, right = level;
            for (int64_t k = std::max(first, s - reach); k < s; ++k) left = std::max(left, mLevelDb[(size_t)k]);
            for (int64_t k = s + 1; k <= std::min(last, s + reach); ++k) right = std::max(right, mLevelDb[(size_t)k]);
            if (std::min(left, right) - level >= 6.0f && s - start >= shortest && last - s >= shortest) {
                parts.emplace_back(start, s - 1);
                start = s;
            }
        }
        parts.emplace_back(start, last);
        return parts;
    }

    // Splits a run where the pitch settles on another note, and adds the notes.
    void splitOnPitch(int64_t first, int64_t last, std::vector<Note>& out) const {
        // Pitch averaged over about one vibrato cycle (±64 ms).
        const int64_t half = slotsFor(0.064);
        std::vector<double> slow((size_t)(last - first + 1));
        double sum = 0.0;
        int64_t low = first, high = first - 1;
        for (int64_t s = first; s <= last; ++s) {
            while (high < std::min(last, s + half)) sum += mPitch[(size_t)++high];
            while (low < s - half) sum -= mPitch[(size_t)low++];
            slow[(size_t)(s - first)] = sum / (double)(high - low + 1);
        }

        const int64_t hold = slotsFor(0.04);
        std::vector<int64_t> starts{first};
        double current = std::round(slow[0]);
        int64_t streak = 0;
        for (int64_t s = first; s <= last; ++s) {
            const double value = slow[(size_t)(s - first)];
            if (std::fabs(value - current) <= 0.65) {
                streak = 0;
                continue;
            }
            if (++streak < hold) {
                continue;
            }
            const double next = std::round(value);
            // Put the boundary where the sung pitch crossed half way.
            const int64_t settled = s - hold + 1;
            const double midpoint = (current + next) / 2.0;
            int64_t boundary = settled;
            for (int64_t k = std::max(starts.back() + 1, settled - half); k <= settled; ++k) {
                if ((mPitch[(size_t)k - 1] - midpoint) * (mPitch[(size_t)k] - midpoint) <= 0.0) {
                    boundary = k;
                }
            }
            if (boundary > starts.back()) {
                starts.push_back(boundary);
            }
            current = next;
            streak = 0;
        }

        // Fragments under 90 ms (a scoop, a slide) join a neighbour.
        const int64_t shortest = slotsFor(0.09);
        std::vector<std::pair<int64_t, int64_t>> parts;
        for (size_t i = 0; i < starts.size(); ++i) {
            parts.emplace_back(starts[i], i + 1 < starts.size() ? starts[i + 1] - 1 : last);
        }
        bool merged = true;
        while (merged && parts.size() > 1) {
            merged = false;
            for (size_t i = 0; i < parts.size(); ++i) {
                if (parts[i].second - parts[i].first + 1 >= shortest) {
                    continue;
                }
                // Into the longer neighbour.
                const bool hasLeft = i > 0, hasRight = i + 1 < parts.size();
                const int64_t leftLength = hasLeft ? parts[i - 1].second - parts[i - 1].first : -1;
                const int64_t rightLength = hasRight ? parts[i + 1].second - parts[i + 1].first : -1;
                if (rightLength > leftLength) {
                    parts[i + 1].first = parts[i].first;
                } else {
                    parts[i - 1].second = parts[i].second;
                }
                parts.erase(parts.begin() + (long)i);
                merged = true;
                break;
            }
        }

        // A long note that drifts, or that a scoop made look lower than it is,
        // can end up in two pieces at nearly the same pitch: one note.
        while (parts.size() > 1) {
            size_t closest = 0;
            double smallest = kSameNote;
            for (size_t i = 0; i + 1 < parts.size(); ++i) {
                const double step = std::fabs(middleMedian(parts[i].first, parts[i].second) -
                                              middleMedian(parts[i + 1].first, parts[i + 1].second));
                if (step < smallest) {
                    smallest = step;
                    closest = i;
                }
            }
            if (smallest >= kSameNote) {
                break;
            }
            parts[closest].second = parts[closest + 1].second;
            parts.erase(parts.begin() + (long)closest + 1);
        }

        for (auto [from, to] : parts) {
            if (to - from + 1 < slotsFor(0.05)) {
                continue;  // a blip
            }
            out.push_back(Note{from, to, middleMedian(from, to), loudest(from, to)});
        }
    }

    double middleMedian(int64_t first, int64_t last) const {
        const int64_t length = last - first + 1;
        std::vector<float> middle(mPitch.begin() + first + length / 4, mPitch.begin() + last + 1 - length / 4);
        std::nth_element(middle.begin(), middle.begin() + (long)middle.size() / 2, middle.end());
        return middle[middle.size() / 2];
    }

    float loudest(int64_t first, int64_t last) const {
        return *std::max_element(mLevelDb.begin() + first, mLevelDb.begin() + last + 1);
    }

    double mHopSeconds = 0.0;
    std::vector<float> mPitch;
    std::vector<float> mLevelDb;
};

}  // namespace pitchtrack
