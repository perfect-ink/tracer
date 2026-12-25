#pragma once

#include <cmath>
#include <vector>

/*
 RBJ cookbook second-order low- and high-pass filter, Butterworth Q. Used to
 clean up what the pitch detector hears (Import Audio's and the Input
 section's Low Cut and High Cut); the audio that plays back is never
 filtered. process() keeps its state between calls and doesn't allocate, so
 it's safe on the render thread.
 */
struct Biquad {
    double b0 = 1, b1 = 0, b2 = 0, a1 = 0, a2 = 0;
    double x1 = 0, x2 = 0, y1 = 0, y2 = 0;

    static Biquad make(double hz, double sampleRate, bool highPass) {
        const double w = 2.0 * M_PI * hz / sampleRate;
        const double alpha = std::sin(w) / (2.0 * M_SQRT1_2);
        const double cosW = std::cos(w);
        const double a0 = 1.0 + alpha;
        Biquad f;
        const double edge = highPass ? (1.0 + cosW) / 2.0 : (1.0 - cosW) / 2.0;
        f.b0 = edge / a0;
        f.b1 = (highPass ? -2.0 * edge : 2.0 * edge) / a0;
        f.b2 = edge / a0;
        f.a1 = -2.0 * cosW / a0;
        f.a2 = (1.0 - alpha) / a0;
        return f;
    }
    static Biquad highPass(double hz, double sampleRate) { return make(hz, sampleRate, true); }
    static Biquad lowPass(double hz, double sampleRate) { return make(hz, sampleRate, false); }

    /// Takes new coefficients and keeps the running state, so a knob turn doesn't click.
    void setCoefficients(const Biquad& other) {
        b0 = other.b0; b1 = other.b1; b2 = other.b2; a1 = other.a1; a2 = other.a2;
    }

    void reset() { x1 = x2 = y1 = y2 = 0; }

    float process(float sample) {
        const double x = sample;
        const double y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2;
        x2 = x1;
        x1 = x;
        y2 = y1;
        y1 = y;
        return (float)y;
    }

    /// Filters a whole buffer from silence.
    void run(std::vector<float>& samples) {
        reset();
        for (float& sample : samples) {
            sample = process(sample);
        }
    }
};
