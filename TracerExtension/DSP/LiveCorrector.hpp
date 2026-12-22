#pragma once

#include <array>
#include <cmath>
#include <cstdint>
#include <vector>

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

 Up to kMaxHarmonies harmony voices follow the corrected note at a number of
 scale steps above or below it (a third above is 2 steps), each from its own
 PSOLA pass over the same input.

 Streaming PSOLA has to see a little of the future (half an analysis window
 to know the pitch, and a grain's worth of samples past each mark), so the
 output runs latencySamples() behind the input. The low-latency setting
 halves the analysis window: it reacts sooner but can't track pitches below
 about 190 Hz at 48 kHz.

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
        // A note held on the MIDI input, or -1. It overrides the scale.
        int midiNote = -1;
        // With no MIDI note held, leave the pitch as sung instead of
        // snapping it to the scale.
        bool passThrough = false;
        // Scale steps from the corrected note for each harmony voice; 0 = off.
        std::array<int, 2> harmonySteps{0, 0};
    };

    static constexpr int kMaxHarmonies = 2;

    static constexpr double kHumanizeMaxMs = 400.0;
    static constexpr double kGlideSeconds = 0.015;
    static constexpr int kHopHistory = 64;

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

    /*
     The same, plus each harmony voice into harmonyOutputs[v] (any can be
     null). A voice that's off, or bypassed, writes silence.
     */
    void process(const float* input, float* output, float* const* harmonyOutputs, int frameCount, bool bypass);

    // The last analysed hop, for the UI meters: fractional MIDI pitch (0 when
    // unvoiced) and the note it is being pulled to.
    double detectedPitch() const { return mDetectedPitch; }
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
            return sampleAt(index) + (sampleAt(index + 1) - sampleAt(index)) * fraction;
        }
    };

private:
    struct Hop {
        int64_t index = -1;
        float pitch = 0.0f;  // fractional MIDI, 0 = unvoiced
        double shift = 0.0;  // semitones
        // Each harmony's interval above the corrected note, in semitones.
        std::array<float, kMaxHarmonies> harmony{};
    };

    // One PSOLA output: the lead (voice 0) or a harmony.
    struct Voice {
        std::vector<float> accumulator;
        bool started = false;
        double nextMark = 0.0;
        int polarity = 0;
        double formant = 1.0;
    };

    void analyze();
    const Hop* hopNear(int64_t position, double& shift) const;
    void synthesize(Voice& voice, int harmony, int64_t blockStart, int frameCount, float* output);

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
    double mDetectedPitch = 0.0;
    double mTargetNote = 0.0;

    std::array<Voice, 1 + kMaxHarmonies> mVoices;
};
