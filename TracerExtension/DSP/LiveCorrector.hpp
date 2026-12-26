#pragma once

#include <array>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <vector>

#include "HopAnalysis.hpp"
#include "PsolaGrain.hpp"
#include "StreamingPsola.hpp"
#include "YinPitchDetector.hpp"

/*
 LiveCorrector

 Auto-Tune style correction of the incoming vocal, with no recording first.
 Every hop it detects the sung pitch (YIN), picks a target (the note held
 on the MIDI input if there is one, otherwise the nearest note the key and
 scale allow, or the sung pitch itself with Pass Through), and eases a pitch shift towards it at the Retune Speed;
 Humanize slows that easing down on held notes so they keep some natural
 movement. A streaming TD-PSOLA pass (the same grains as PsolaRenderer, via
 PsolaGrain.hpp) applies the shift, and the Formant setting moves the
 formants or, at 0, keeps them where they were sung.

 With autoKey it works out the key itself: it keeps a running, slowly
 forgetting tally of how long each pitch class is sung, checks it against
 the major and minor key profiles (KeyDetector.hpp) twice a second, and
 snaps to that key's scale once the same key has come up twice in a row
 after a few seconds of singing. Until then it snaps to the nearest
 semitone.

 Streaming PSOLA has to see a little of the future (half an analysis window
 to know the pitch, and a grain's worth of samples past each mark), so the
 output runs latencySamples() behind the input. The low-latency setting
 predicts that future instead (StreamingPsola.hpp), for singing through on
 stage: it runs kFastDelaySeconds behind and follows pitches down to
 kFastMinFrequencyHz, but the first 10 to 40 ms of a note, before its pitch
 is known, come out as sung.

 prepare() allocates; process() is render-thread safe.
 */
class LiveCorrector {
public:
    struct Settings {
        uint16_t scaleMask = 0x0FFF;  // allowed pitch classes, bit 0 = C
        double retuneMs = 20.0;       // 0 = instant
        double humanize = 0.0;        // 0...1
        double formantSemitones = 0.0;
        double gateDb = -40.0;
        double sensitivity = 0.5;
        tracing::VoiceRange voice;    // settles close calls between octaves
        // A note held on the MIDI input, or -1. It overrides the scale.
        int midiNote = -1;
        // With no MIDI note held, leave the pitch as sung instead of
        // snapping it to the scale.
        bool passThrough = false;
        // Work the key and scale out from the singing; scaleMask is ignored.
        bool autoKey = false;
    };

    // How much singing the key guess needs before it's used, how long the
    // tally remembers, and how often the guess is checked.
    static constexpr double kAutoKeyMinimumSeconds = 3.0;
    static constexpr double kAutoKeyMemorySeconds = 30.0;
    static constexpr double kAutoKeyCheckSeconds = 0.5;

    static constexpr double kHumanizeMaxMs = 400.0;
    static constexpr double kGlideSeconds = 0.015;
    static constexpr int kHopHistory = 64;

    // The low-latency setting: how far behind the input it runs, how often it
    // looks at the pitch, and the lowest pitch it follows.
    static constexpr double kFastDelaySeconds = 0.005;
    static constexpr double kFastHopSeconds = 0.0027;
    static constexpr double kFastMinFrequencyHz = 75.0;

    void prepare(double sampleRate, int maxFrames, bool lowLatency);
    void reset();

    bool isLowLatency() const { return mLowLatency; }
    int latencySamples() const { return mLatency; }

    void setSettings(const Settings& settings) { mSettings = settings; }

    /*
     Corrects `input` into `output` (frameCount <= maxFrames), latencySamples()
     late. With `bypass`, the input comes out unchanged but still delayed, so
     the host's latency compensation stays right.
     */
    void process(const float* input, float* output, int frameCount, bool bypass);

    // The last analysed hop, for the UI meters: fractional MIDI pitch (0 when
    // unvoiced) and the note it is being pulled to.
    double detectedPitch() const { return mDetectedPitch; }

    // The key autoKey settled on: the tonic (0 = C), plus 12 when minor;
    // -1 before it has settled. Safe to read from another thread.
    int autoKey() const { return mAutoKey.load(std::memory_order_relaxed); }
    double targetNote() const { return mTargetNote; }

    // An audio source over the input history, addressed by absolute sample.
    struct History {
        std::vector<float> data;
        uint64_t mask = 0;
        int64_t written = 0;

        float sampleAt(int64_t index) const {
            if (index < 0 || index >= written || written - index > (int64_t)data.size()) {
                return 0.0f;
            }
            return data[(size_t)((uint64_t)index & mask)];
        }
        float readInterpolated(double position) const {
            const double floorPosition = std::floor(position);
            const auto index = (int64_t)floorPosition;
            const auto fraction = (float)(position - floorPosition);
            return psola::hermite(sampleAt(index - 1), sampleAt(index), sampleAt(index + 1), sampleAt(index + 2), fraction);
        }
    };

private:
    struct Hop {
        int64_t index = -1;
        float pitch = 0.0f;  // fractional MIDI, 0 = unvoiced
        double shift = 0.0;  // semitones
    };

    void pushInput(float sample, bool analyzing);
    void analyze();
    void processFast(const float* input, float* output, int frameCount);
    double formantRatio() const;
    uint16_t currentScaleMask();
    void updateAutoKey(double pitch, double hopSeconds);
    const Hop* hopNear(int64_t position, double& shift) const;

    double mSampleRate = 48000.0;
    int mMaxFrames = 0;
    bool mLowLatency = false;
    int mWindow = 1024;
    int mHop = 256;
    int mLatency = 1536;
    double mMaxPeriod = 512.0;
    double mMinPeriod = 32.0;
    double mUnvoicedPeriod = 240.0;

    Settings mSettings;
    YinPitchDetector mDetector;
    History mHistory;
    std::vector<float> mWindowBuffer;
    std::array<Hop, kHopHistory> mHops{};
    int64_t mHopCount = 0;
    int mSinceHop = 0;

    double mShift = 0.0;
    int mHeldNote = -1;
    double mHeldSeconds = 0.0;
    std::array<double, 12> mKeyWeights{};
    double mSinceKeyCheck = 0.0;
    int mKeyCandidate = -1;
    // An atomic that copies, so LiveCorrector (and the kernel, which Swift
    // imports by value) stays copyable.
    struct SharedInt {
        std::atomic<int> value;
        explicit SharedInt(int initial) : value(initial) {}
        SharedInt(const SharedInt& other) : value(other.value.load(std::memory_order_relaxed)) {}
        SharedInt& operator=(const SharedInt& other) {
            value.store(other.value.load(std::memory_order_relaxed), std::memory_order_relaxed);
            return *this;
        }
        int load(std::memory_order order) const { return value.load(order); }
        void store(int v, std::memory_order order) { value.store(v, order); }
    };
    SharedInt mAutoKey{-1};
    double mDetectedPitch = 0.0;
    double mTargetNote = 0.0;

    std::vector<float> mAccumulator;
    bool mStarted = false;
    double mNextMark = 0.0;
    psola::GrainAligner mAligner;
    psola::LevelMatcher mLevel;
    StreamingPsola mStreaming;
    StreamingPsola::Voice mVoice;
    double mFormant = 1.0;
};
