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

 1. Several guesses per hop, from more than one listen. The take is analyzed
    with a short window, which follows quick notes, and a long one, which
    hears through noise. YIN keeps every dip in its difference function (the
    true period, its double, half of it), a pitch both windows hear counts
    for more than one only one of them does, and a Viterbi search picks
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
 5. A stretch that could as well be an octave higher or lower goes where the
    singing around it is (settleOctaves).
 6. Vibrato, scoops and falls don't make extra notes. A second cheapest-path
    search cuts the pitch line into held notes and the slides between them
    (splitOnPitch). A fragment under 70 ms joins its neighbour, and so do
    two pieces less than 0.75 semitones apart. A note's pitch is the median
    while it's held, so the slides around it don't pull it.

 Analysis runs at about 22-24 kHz (the input is low-passed and decimated),
 so a 1024-sample window reaches down to 55 Hz.

 Allocates; main or background thread only, never the render thread.
 */
namespace pitchtrack {

struct Options {
    float gateThresholdDb = -40.0f;
    float sensitivity = 0.5f;  // YIN confidence needed to count as pitched
    int lowestNote = 0;        // outside this MIDI range counts as unvoiced
    int highestNote = 127;
    double noteSplit = 0.5;    // 0...1: how readily a change of pitch starts a new note
    double joinGapSeconds = 0.0;  // notes at one pitch this close together are one note; 0 = off
    double nearbyPitch = 0.0;     // about where the singing around this audio sits (MIDI); 0 = not known
};

struct Note {
    int64_t firstSlot;  // hop slots, inclusive
    int64_t lastSlot;
    double pitch;       // median sung pitch while held, fractional MIDI
    float levelDb;      // loudest hop
    float octaveMargin; // how clearly this octave beat the ones beside it; 0 = not at all
};

class Tracker {
public:
    static constexpr int kWindow = 1024;
    static constexpr int kShortWindow = 640;
    static constexpr int kLevelWindow = 320;
    static constexpr double kUnheardDip = 0.7;    // how bad a pitch looks to a window that doesn't hear it
    static constexpr int kMaxCandidates = 5;
    static constexpr double kVoicingSwitchCost = 0.6;
    static constexpr double kUnvoicedCost = 1.0;
    static constexpr double kOutOfRangeCost = 3.0;
    static constexpr double kRangeMargin = 7.0;   // semitones past the singer's 10th/90th percentile
    static constexpr double kSameNote = 0.75;     // neighbours closer than this, in semitones, are one note
    // Finding held notes; costs are per second. See splitOnPitch().
    static constexpr double kLevelStep = 0.25;    // how finely held pitches are tried, in semitones
    static constexpr double kFreeWobble = 0.3;    // semitones from the note that cost nothing
    static constexpr double kFarthest = 1.5;      // further away than this costs no more
    static constexpr double kHoldCost = 150.0;    // per semitone away
    static constexpr double kSlideCost = 20.0;
    static constexpr double kStillCost = 230.0;   // sliding while the pitch stays put
    static constexpr double kSlideSpeed = 3.5;    // semitones per second that count as moving
    // Where the voice rests on a pitch, that pitch counts for more: a quick
    // note rests on its own, while vibrato and drift keep moving.
    static constexpr double kRestReach = 0.022;   // seconds either side that have to rest
    static constexpr double kRestRange = 0.15;    // semitones it can wander and still rest
    static constexpr double kRestWeight = 4.0;    // times the cost of holding another pitch or sliding
    static constexpr double kRestFreeWobble = 0.2;
    static constexpr double kNewNoteCost = 5.0;
    static constexpr double kShortestNote = 0.07; // seconds
    // Settling octaves; see settleOctaves().
    static constexpr double kPieceJump = 6.0;       // semitones from one hop to the next that end a piece
    static constexpr double kOctaveNearby = 4.0;    // seconds either side that count as nearby
    static constexpr double kSureOctave = 3.0;      // the cost of an octave the sound doesn't point to
    static constexpr double kDoubtfulOctave = 0.3;  // the cost of keeping one the sound does speak against
    static constexpr double kDoubtfulRise = 0.5;    // and of moving a piece up when it does
    static constexpr double kMostDoubt = 2.5;
    static constexpr double kNever = 1.0e6;
    static constexpr double kEvenDip = 0.005;       // dips under this are as good as each other
    static constexpr double kHighestDip = 0.2;      // an octave up has to repeat at least this well
    static constexpr double kNoHarmonicsDb = 0.0;     // between the line's harmonics, when the voice isn't an octave lower
    static constexpr double kClearHarmonicsDb = 6.0;  // and when it is
    static constexpr double kHarmonicsShare = 0.7;    // of kSureOctave that clear ones take off
    static constexpr double kHarmonicsSeconds = 0.06;  // a shorter piece takes off less
    static constexpr double kFreeLeap = 7.0;        // semitones between pieces that cost nothing
    static constexpr double kFreeDistance = 8.0;    // and from the singing nearby
    static constexpr double kLeapCost = 2.0;        // per octave past that, less after a rest
    static constexpr double kDistanceCost = 2.0;
    static constexpr double kJoinedPitch = 0.75;  // closer than this, in semitones, Join Gaps calls one pitch
    static constexpr double kNoisyCrossings = 0.3;  // zero crossings per sample at the analysis rate
    static constexpr double kClearlyPitched = 0.15; // a dip this deep is a voice, however bright the vowel

    /*
     Tracks `count` samples at `sampleRate`, one slot per `hop` samples. Slot
     s is centred on sample s * hop.
     */
    void analyze(const float* samples, int64_t count, double sampleRate, int hop, const Options& options) {
        mHopSeconds = (double)hop / sampleRate;
        setNoteOptions(options);
        const int64_t slots = std::max<int64_t>(0, (count + hop - 1) / hop);
        mPitch.assign((size_t)slots, 0.0f);
        mLevelDb.assign((size_t)slots, -120.0f);
        mOctaveMargin.assign((size_t)slots, 0.0f);
        if (slots == 0) {
            return;
        }

        int factor = 1;
        while (factor < 4 && sampleRate / (factor * 2) >= 20000.0 && hop % (factor * 2) == 0) {
            factor *= 2;
        }
        const double rate = sampleRate / factor;
        const std::vector<float> decimated = decimate(samples, count, sampleRate, factor);

        YinPitchDetector longListen, shortListen;
        longListen.prepare(rate, kWindow);
        shortListen.prepare(rate, kShortWindow);
        // Half the short window holds one period of this; lower pitches only the long one can hear.
        const double lowestShort = 1.1 * rate / (kShortWindow / 2);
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
            // Level and zero crossings over the middle 13 ms.
            const float* middle = window.data() + (kWindow - kLevelWindow) / 2;
            double sumSquares = 0.0;
            int crossings = 0;
            for (int i = 0; i < kLevelWindow; ++i) {
                sumSquares += (double)middle[i] * middle[i];
                if (i > 0 && (middle[i] >= 0.0f) != (middle[i - 1] >= 0.0f)) {
                    ++crossings;
                }
            }
            h.levelDb = amplitudeToDecibels((float)std::sqrt(sumSquares / (kLevelWindow)));
            h.noisy = (double)crossings / (kLevelWindow) > kNoisyCrossings;
            mLevelDb[(size_t)s] = h.levelDb;

            PitchCandidate found[16];
            int n = shortListen.candidates(window.data() + (kWindow - kShortWindow) / 2, found, 16);
            PitchCandidate alsoFound[16];
            const int others = longListen.candidates(window.data(), alsoFound, 16);
            n = combine(found, n, alsoFound, others, 16, lowestShort);
            // Keep the most periodic few, then put them back in period order.
            std::array<PitchCandidate, 16> heard;
            std::copy(found, found + n, heard.begin());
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
                if (h.noisy && found[i].dip > kClearlyPitched) {
                    cost += 1.5;
                }
                h.pitch[(size_t)h.count] = pitch;
                h.cost[(size_t)h.count] = cost;
                h.dip[(size_t)h.count] = std::find_if(heard.begin(), heard.begin() + n, [&](const PitchCandidate& c) {
                    return c.frequencyHz == found[i].frequencyHz;
                })->dip;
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
        foldShortOctaves();
        settleOctaves(hops, decimated, (double)hop / factor, rate, options.nearbyPitch);
    }

    /*
     How the tracked pitch is cut into notes. `notes()` can be asked again
     after changing these, without analyzing the audio again.
     */
    void setNoteOptions(const Options& options) {
        // -1...1, with the tuned constants in the middle. Each end is four
        // times harder or easier for a new note to start.
        const double split = 2.0 * std::clamp(options.noteSplit, 0.0, 1.0) - 1.0;
        mNewNoteCost = kNewNoteCost * std::pow(4.0, -split);
        mShortestNote = kShortestNote * std::pow(2.0, -split);
        mSameNote = kSameNote * std::pow(split < 0.0 ? 3.0 : 1.5, -split);
        mJoinGapSeconds = options.joinGapSeconds;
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
        if (mJoinGapSeconds > 0.0) {
            joinGaps(result);
        }
        return result;
    }

private:
    struct Hop {
        std::array<double, kMaxCandidates> pitch{};
        std::array<double, kMaxCandidates> cost{};
        std::array<double, kMaxCandidates> dip{};  // how badly the period repeats
        int count = 0;
        float levelDb = -120.0f;
        bool noisy = false;
    };

    /*
     In a raspy voice every other cycle can match better than the next one, so
     the line drops an octave for a moment with no gap in the sound. A stretch
     under 150 ms that's an octave from a longer one it touches moves to its octave.
     */
    void foldShortOctaves() {
        const auto isOctave = [&](size_t s) {  // a jump from slot s - 1 to s
            return mPitch[s - 1] > 0.0f && mPitch[s] > 0.0f && std::fabs(std::fabs(mPitch[s] - mPitch[s - 1]) - 12.0f) < 0.7f;
        };
        for (bool moved = true; moved;) {
            moved = false;
            for (size_t s = 1; s < mPitch.size() && !moved; ++s) {
                if (!isOctave(s)) {
                    continue;
                }
                size_t from = s - 1, to = s;
                while (from > 0 && mPitch[from - 1] > 0.0f && !isOctave(from)) --from;
                while (to + 1 < mPitch.size() && mPitch[to + 1] > 0.0f && !isOctave(to + 1)) ++to;
                const size_t before = s - from, after = to - s + 1;
                if ((int64_t)std::min(before, after) >= slotsFor(0.15)) {
                    continue;
                }
                const float up = mPitch[s] > mPitch[s - 1] ? 12.0f : -12.0f;
                if (before < after) {
                    for (size_t k = from; k < s; ++k) mPitch[k] += up;
                } else {
                    for (size_t k = s; k <= to; ++k) mPitch[k] -= up;
                }
                moved = true;
            }
        }
    }

    /*
     A thin vowel can put nearly all of its sound in the even harmonics, and
     then a note reads an octave high; in a raspy voice every other cycle
     can match best, and it reads an octave low. The sound alone can't always
     tell, so each unbroken piece of the line may move an octave, by the cheapest way
     through all of them. It weighs how much better one period repeats than
     the other against how far the pitch leaps from the pieces before and after
     and how far it lies from the singing within a few seconds. On a note that
     really is that high, twice its period repeats no better, so real leaps stay.
     */
    void settleOctaves(const std::vector<Hop>& hops, const std::vector<float>& audio, double hopSamples, double rate,
                       double nearbyPitch) {
        struct Piece {
            size_t first, last;
            double pitch;
            std::array<double, 3> cost;  // an octave down, as it is, an octave up
        };
        std::vector<Piece> pieces;
        for (size_t s = 0; s < mPitch.size(); ++s) {
            if (mPitch[s] <= 0.0f) {
                continue;
            }
            const size_t first = s;
            while (s + 1 < mPitch.size() && mPitch[s + 1] > 0.0f && std::fabs(mPitch[s + 1] - mPitch[s]) < kPieceJump) {
                ++s;
            }
            pieces.push_back({first, s, 0.0, {}});
        }
        if (pieces.empty()) {
            return;
        }
        // Twice, because the first round can put right what the second compares with.
        for (int round = 0; round < 2; ++round) {
            for (Piece& piece : pieces) {
                piece.pitch = median({mPitch.begin() + (long)piece.first, mPitch.begin() + (long)piece.last + 1});
                piece.cost = octaveCosts(hops, piece.first, piece.last, [&](double higher) {
                    return missedHarmonicsDb(audio, piece.first, piece.last, higher, hopSamples, rate);
                });
                const double around = pitchAround(piece.first, piece.last, nearbyPitch);
                for (int k = 0; around > 0.0 && k < 3; ++k) {
                    const double away = std::fabs(piece.pitch + 12.0 * (k - 1) - around);
                    piece.cost[(size_t)k] += kDistanceCost * std::max(0.0, away - kFreeDistance) / 12.0;
                }
            }
            const auto leapCost = [&](size_t i, int before, int after) {  // from piece i - 1 to piece i
                const double rest = (double)(pieces[i].first - pieces[i - 1].last - 1) * mHopSeconds;
                const double leap = std::fabs(pieces[i].pitch - pieces[i - 1].pitch + 12.0 * (after - before));
                return kLeapCost * std::exp(-rest) * std::max(0.0, leap - kFreeLeap) / 12.0;
            };
            // The cheapest way to each octave of each piece from the start, and on from there to the end.
            const std::array<double, 3> unknown = {kNever, kNever, kNever};
            std::vector<std::array<double, 3>> upTo(pieces.size(), unknown), onward(pieces.size(), unknown);
            upTo.front() = pieces.front().cost;
            onward.back() = {0.0, 0.0, 0.0};
            for (size_t i = 1; i < pieces.size(); ++i) {
                for (int k = 0; k < 3; ++k) {
                    for (int j = 0; j < 3; ++j) {
                        upTo[i][(size_t)k] = std::min(upTo[i][(size_t)k],
                                                      upTo[i - 1][(size_t)j] + pieces[i].cost[(size_t)k] + leapCost(i, j, k));
                    }
                }
            }
            for (size_t i = pieces.size() - 1; i > 0; --i) {
                for (int j = 0; j < 3; ++j) {
                    for (int k = 0; k < 3; ++k) {
                        onward[i - 1][(size_t)j] = std::min(onward[i - 1][(size_t)j],
                                                            onward[i][(size_t)k] + pieces[i].cost[(size_t)k] + leapCost(i, j, k));
                    }
                }
            }
            bool moved = false;
            for (size_t i = 0; i < pieces.size(); ++i) {
                std::array<double, 3> whole{};
                for (size_t k = 0; k < 3; ++k) {
                    whole[k] = upTo[i][k] + onward[i][k];
                }
                const auto best = std::min_element(whole.begin(), whole.end());
                const auto k = (int)(best - whole.begin());
                const double cheapest = *best;
                *best = std::numeric_limits<double>::infinity();
                const double margin = *std::min_element(whole.begin(), whole.end()) - cheapest;
                for (size_t s = pieces[i].first; s <= pieces[i].last; ++s) {
                    mPitch[s] += 12.0f * (float)(k - 1);
                    mOctaveMargin[s] = (float)margin;
                }
                moved = moved || k != 1;
            }
            if (!moved) {
                return;
            }
        }
    }

    // What the sound says about slots `first` to `last`: the cost of moving them
    // an octave down, of leaving them, and of moving them up. `missedDb(h)` is
    // how clearly the harmonics show of a voice an octave below `h` semitones up.
    template <typename MissedDb>
    std::array<double, 3> octaveCosts(const std::vector<Hop>& hops, size_t first, size_t last, MissedDb missedDb) const {
        const double unheard = 0.8;
        const auto count = (double)(last - first + 1);
        double upDip = 0.0, downIsBetter = 0.0, hereIsBetter = 0.0;  // the last two: than the octave above
        double heardDown = 0.0, heardUp = 0.0;
        for (size_t s = first; s <= last; ++s) {
            const auto dipAt = [&](double pitch) {
                double dip = unheard;
                for (size_t i = 0; i < (size_t)hops[s].count; ++i) {
                    if (std::fabs(hops[s].pitch[i] - pitch) < 0.8) {
                        dip = std::min(dip, hops[s].dip[i]);
                    }
                }
                return dip;
            };
            const double here = dipAt(mPitch[s]), down = dipAt(mPitch[s] - 12.0), up = dipAt(mPitch[s] + 12.0);
            downIsBetter += std::log((here + kEvenDip) / (down + kEvenDip)) / count;
            hereIsBetter += std::log((up + kEvenDip) / (here + kEvenDip)) / count;
            upDip += up / count;
            heardDown += (down < unheard) / count;
            heardUp += (up < unheard) / count;
        }
        downIsBetter = std::clamp(downIsBetter, 0.0, kMostDoubt);
        hereIsBetter = std::clamp(hereIsBetter, 0.0, kMostDoubt);
        std::array<double, 3> cost{kNever, 0.0, kNever};
        // A raspy voice has these harmonics too, so they make the lower octave
        // cheaper without ever making it free. A breath can look like them for a moment.
        const auto lowerShows = [&](double higher) {
            const double shown = (missedDb(higher) - kNoHarmonicsDb) / (kClearHarmonicsDb - kNoHarmonicsDb);
            return kHarmonicsShare * std::min(1.0, count * mHopSeconds / kHarmonicsSeconds) * std::clamp(shown, 0.0, 1.0);
        };
        if (heardDown > 0.5) {
            cost[0] = kSureOctave * std::max(0.0, 1.0 - std::max(downIsBetter, lowerShows(0.0)));
            cost[1] += kDoubtfulOctave * downIsBetter;
        }
        if (heardUp > 0.5) {
            cost[1] += kSureOctave * std::max(0.0, 1.0 - std::max(hereIsBetter, lowerShows(12.0)));
            cost[2] = kDoubtfulRise * hereIsBetter + kSureOctave * std::max(0.0, upDip - kHighestDip);
        }
        return cost;
    }

    /*
     A note an octave lower than the line has harmonics half way between the
     line's own. How far they stand above the gaps on either side of them, in
     decibels, over slots `first` to `last`, taking the line to be `higher`
     semitones up. 0 when the pitch is too low to tell them apart.
     */
    double missedHarmonicsDb(const std::vector<float>& audio, size_t first, size_t last, double higher, double hopSamples,
                             double rate) const {
        double between = 0.0, gaps = 0.0;
        const auto step = (size_t)std::max<int64_t>(1, slotsFor(0.01));
        for (size_t s = first; s <= last; s += step) {
            const double frequency = midiToFrequency(mPitch[s] + higher);
            if (frequency / 4.0 < 2.0 * rate / kWindow) {
                continue;
            }
            const auto start = (int64_t)((double)s * hopSamples) - kWindow / 2;
            for (int harmonic = 0; harmonic < 5 && (harmonic + 1) * frequency < 0.4 * rate; ++harmonic) {
                between += powerAt(audio, start, (harmonic + 0.5) * frequency / rate);
                gaps += (powerAt(audio, start, (harmonic + 0.25) * frequency / rate)
                    + powerAt(audio, start, (harmonic + 0.75) * frequency / rate)) / 2.0;
            }
        }
        return gaps > 0.0 ? 10.0 * std::log10((between + 1.0e-12) / (gaps + 1.0e-12)) : 0.0;
    }

    // The power at a frequency, in cycles per sample, over a Hann window from `start` (Goertzel).
    static double powerAt(const std::vector<float>& audio, int64_t start, double frequency) {
        const double turn = 2.0 * std::cos(2.0 * M_PI * frequency);
        double one = 0.0, two = 0.0;
        for (int i = 0; i < kWindow; ++i) {
            const int64_t index = start + i;
            const double sample = index >= 0 && index < (int64_t)audio.size() ? audio[(size_t)index] : 0.0;
            const double window = 0.5 - 0.5 * std::cos(2.0 * M_PI * (i + 0.5) / kWindow);
            const double now = window * sample + turn * one - two;
            two = one;
            one = now;
        }
        return one * one + two * two - turn * one * two;
    }

    // The middle of the singing within a few seconds of slots `first` to
    // `last`, 0 if there's hardly any. A short take leans on `nearbyPitch`.
    double pitchAround(size_t first, size_t last, double nearbyPitch) const {
        const auto reach = (size_t)slotsFor(kOctaveNearby);
        std::vector<float> around;
        for (size_t s = first - std::min(first, reach); s < std::min(mPitch.size(), last + reach + 1); ++s) {
            if (mPitch[s] > 0.0f && (s < first || s > last)) {
                around.push_back(mPitch[s]);
            }
        }
        if (nearbyPitch > 0.0) {
            around.resize(std::max(around.size(), reach), (float)nearbyPitch);
        }
        return around.size() < (size_t)slotsFor(0.1) ? 0.0 : median(std::move(around));
    }

    /*
     Joins two windows' guesses into `found`, shortest period first, and
     returns how many there are. A pitch both heard gets the average of the
     two; one that only one heard counts against the other's silence, unless
     it's below `lowestShort`, too low for the short window.
     */
    static int combine(PitchCandidate* found, int count, const PitchCandidate* others, int otherCount, int capacity,
                       double lowestShort) {
        std::array<bool, 16> heardTwice{};
        const int first = count;
        for (int i = 0; i < otherCount; ++i) {
            const double pitch = frequencyToMidiNoteFloat(others[i].frequencyHz);
            int nearest = -1;
            double distance = 0.7;  // semitones
            for (int k = 0; k < first; ++k) {
                const double away = std::fabs(frequencyToMidiNoteFloat(found[k].frequencyHz) - pitch);
                if (!heardTwice[(size_t)k] && away < distance) {
                    nearest = k;
                    distance = away;
                }
            }
            if (nearest >= 0) {
                PitchCandidate& both = found[nearest];
                both.frequencyHz = std::sqrt(both.frequencyHz * others[i].frequencyHz);
                both.dip = (both.dip + others[i].dip) / 2.0;
                heardTwice[(size_t)nearest] = true;
            } else if (count < capacity) {
                found[count++] = others[i];
            }
        }
        for (int k = 0; k < count; ++k) {
            if (!heardTwice[(size_t)k] && found[k].frequencyHz >= lowestShort) {
                found[k].dip = (found[k].dip + std::max(kUnheardDip, found[k].dip)) / 2.0;
            }
        }
        std::sort(found, found + count, [](const PitchCandidate& a, const PitchCandidate& b) {
            return a.frequencyHz > b.frequencyHz;
        });
        return count;
    }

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

    // A note that starts within the gap after one at the same pitch carries it on.
    void joinGaps(std::vector<Note>& notes) const {
        std::vector<Note> joined;
        for (const Note& note : notes) {
            if (!joined.empty()) {
                Note& last = joined.back();
                const double gap = (double)(note.firstSlot - last.lastSlot - 1) * mHopSeconds;
                if (gap <= mJoinGapSeconds && std::fabs(note.pitch - last.pitch) < kJoinedPitch) {
                    const auto before = (double)(last.lastSlot - last.firstSlot + 1);
                    const auto added = (double)(note.lastSlot - note.firstSlot + 1);
                    last.pitch = (last.pitch * before + note.pitch * added) / (before + added);
                    last.lastSlot = note.lastSlot;
                    last.levelDb = std::max(last.levelDb, note.levelDb);
                    last.octaveMargin = std::min(last.octaveMargin, note.octaveMargin);
                    continue;
                }
            }
            joined.push_back(note);
        }
        notes = std::move(joined);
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

    /*
     Cuts a run into held notes and the slides between them, and adds the
     notes. Every hop is either held, on some pitch, or sliding. Holding
     costs more the further the voice is from that pitch (a little wobble is
     free), sliding is cheap while the pitch really moves and dear while it
     stays put, and starting a new note costs a fixed amount; the cheapest
     reading of the whole run wins. Both count for more where the voice
     rests on a pitch. So a scoop or a fall is a slide, not a string of
     short notes, while a quick note that is held at all still counts.

     A slide belongs to the note it leads into or, at the end of a run, the
     one it falls from. Between two notes it's shared where the pitch is half way.
     */
    void splitOnPitch(int64_t first, int64_t last, std::vector<Note>& out) const {
        const auto count = (size_t)(last - first + 1);
        if ((int64_t)count < slotsFor(0.05)) {
            return;  // a blip
        }
        const auto [lowest, highest] = std::minmax_element(mPitch.begin() + first, mPitch.begin() + last + 1);
        const double base = (double)*lowest;
        const auto levels = (size_t)std::ceil(((double)*highest - base) / kLevelStep) + 1;
        const size_t sliding = levels;  // the last state
        // Costs are per second of singing, so the hop length doesn't matter.
        const int64_t reach = slotsFor(0.02);
        const std::vector<bool> resting = restingSlots(first, last);
        const auto slideCost = [&](size_t index) {
            const int64_t before = std::max(first, first + (int64_t)index - reach);
            const int64_t after = std::min(last, first + (int64_t)index + reach);
            const double speed = std::fabs(mPitch[(size_t)after] - mPitch[(size_t)before]) /
                (mHopSeconds * (double)(after - before));
            return mHopSeconds * (speed >= kSlideSpeed ? kSlideCost : kStillCost * (resting[index] ? kRestWeight : 1.0));
        };

        std::vector<double> total(levels + 1), next(levels + 1);
        std::vector<int32_t> from(count * (levels + 1));
        const auto holdCost = [&](size_t index, size_t level) {
            const double away = std::fabs((double)mPitch[(size_t)first + index] - (base + kLevelStep * (double)level));
            const double weight = resting[index] ? kRestWeight : 1.0;
            const double wobble = resting[index] ? kRestFreeWobble : kFreeWobble;
            return weight * kHoldCost * mHopSeconds * std::min(kFarthest, std::max(0.0, away - wobble));
        };
        for (size_t j = 0; j < levels; ++j) {
            total[j] = holdCost(0, j);
        }
        total[sliding] = slideCost(0);
        for (size_t i = 1; i < count; ++i) {
            const auto best = (size_t)(std::min_element(total.begin(), total.begin() + (long)levels) - total.begin());
            int32_t* came = &from[i * (levels + 1)];
            for (size_t j = 0; j < levels; ++j) {
                double cost = total[j];
                came[j] = (int32_t)j;
                if (total[best] + mNewNoteCost < cost) {
                    cost = total[best] + mNewNoteCost;
                    came[j] = (int32_t)best;
                }
                if (total[sliding] + mNewNoteCost / 2.0 < cost) {
                    cost = total[sliding] + mNewNoteCost / 2.0;
                    came[j] = (int32_t)sliding;
                }
                next[j] = cost + holdCost(i, j);
            }
            const bool held = total[best] + mNewNoteCost / 2.0 < total[sliding];
            came[sliding] = (int32_t)(held ? best : sliding);
            next[sliding] = (held ? total[best] + mNewNoteCost / 2.0 : total[sliding]) + slideCost(i);
            std::swap(total, next);
        }

        // Read it back as held stretches: [first, last] and the level held.
        struct Held {
            int64_t first, last;
            size_t level;
        };
        std::vector<Held> held;
        auto state = (size_t)(std::min_element(total.begin(), total.end()) - total.begin());
        for (size_t i = count; i-- > 0;) {
            const int64_t slot = first + (int64_t)i;
            if (state != sliding) {
                if (!held.empty() && held.back().level == state && held.back().first == slot + 1) {
                    held.back().first = slot;
                } else {
                    held.push_back({slot, slot, state});
                }
            }
            state = i > 0 ? (size_t)from[i * (levels + 1) + state] : state;
        }
        std::reverse(held.begin(), held.end());
        if (held.empty()) {
            held.push_back({first, last, 0});  // one long slide
        }

        struct Part {
            int64_t first, last;
            std::vector<float> pitches;  // while held
        };
        std::vector<Part> parts;
        for (size_t i = 0; i < held.size(); ++i) {
            Part part{first, last, {mPitch.begin() + held[i].first, mPitch.begin() + held[i].last + 1}};
            if (i > 0) {
                const double middle = (median(parts.back().pitches) + median(part.pitches)) / 2.0;
                int64_t boundary = held[i].first;
                for (int64_t k = held[i - 1].last + 1; k <= held[i].first; ++k) {
                    if ((mPitch[(size_t)k - 1] - middle) * (mPitch[(size_t)k] - middle) <= 0.0) {
                        boundary = k;
                    }
                }
                parts.back().last = boundary - 1;
                part.first = boundary;
            }
            parts.push_back(std::move(part));
        }

        // Fragments under 70 ms join their longer neighbour, and two pieces
        // at nearly the same pitch are one note that drifts.
        const auto join = [&](size_t left) {
            Part& into = parts[left];
            const Part& other = parts[left + 1];
            into.last = other.last;
            into.pitches.insert(into.pitches.end(), other.pitches.begin(), other.pitches.end());
            parts.erase(parts.begin() + (long)left + 1);
        };
        const auto length = [&](size_t i) { return parts[i].last - parts[i].first + 1; };
        for (size_t i = 0; parts.size() > 1 && i < parts.size();) {
            if (length(i) >= slotsFor(mShortestNote)) {
                ++i;
                continue;
            }
            const bool left = i + 1 == parts.size() || (i > 0 && length(i - 1) >= length(i + 1));
            // The neighbour keeps its own pitch.
            parts[i].pitches.clear();
            join(left ? i - 1 : i);
            i = 0;
        }
        for (size_t i = 0; i + 1 < parts.size();) {
            if (std::fabs(median(parts[i].pitches) - median(parts[i + 1].pitches)) < mSameNote) {
                join(i);
                i = 0;
            } else {
                ++i;
            }
        }
        for (Part& part : parts) {
            out.push_back(Note{part.first, part.last, median(part.pitches), loudest(part.first, part.last),
                               octaveMargin(part.first, part.last)});
        }
    }

    // Which slots of a run have the voice resting on one pitch around them.
    std::vector<bool> restingSlots(int64_t first, int64_t last) const {
        std::vector<bool> resting((size_t)(last - first + 1), false);
        const int64_t reach = slotsFor(kRestReach);
        for (int64_t s = first + reach; s + reach <= last; ++s) {
            const auto [low, high] = std::minmax_element(mPitch.begin() + s - reach, mPitch.begin() + s + reach + 1);
            resting[(size_t)(s - first)] = *high - *low < kRestRange;
        }
        return resting;
    }

    static double median(std::vector<float> values) {
        std::nth_element(values.begin(), values.begin() + (long)values.size() / 2, values.end());
        return values[values.size() / 2];
    }

    float loudest(int64_t first, int64_t last) const {
        return *std::max_element(mLevelDb.begin() + first, mLevelDb.begin() + last + 1);
    }

    float octaveMargin(int64_t first, int64_t last) const {
        return *std::min_element(mOctaveMargin.begin() + first, mOctaveMargin.begin() + last + 1);
    }

    double mHopSeconds = 0.0;
    double mNewNoteCost = kNewNoteCost;
    double mShortestNote = kShortestNote;
    double mSameNote = kSameNote;
    double mJoinGapSeconds = 0.0;
    std::vector<float> mPitch;
    std::vector<float> mLevelDb;
    std::vector<float> mOctaveMargin;
};

}  // namespace pitchtrack
