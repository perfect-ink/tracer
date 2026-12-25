import Foundation

/*
 The host's tempo and time signature, and where its bars fall on Tracer's
 timeline (seconds from the host's beat 0). A plugin only hears the tempo
 and time signature at the playhead, so in a set whose tempo or meter
 changes partway through, the bars are laid out as if the current ones held
 for the whole song.
 */
struct HostMeter: Equatable {
    var tempo: Double = 120
    var top: Double = 4
    var bottom: Int = 4
    /// Where bar 1 starts, in quarter-note beats from the timeline's zero.
    var phaseBeats: Double = 0

    private var safeTempo: Double { max(20, tempo) }
    private var safeTop: Double { top > 0 ? top : 4 }
    private var safeBottom: Double { bottom > 0 ? Double(bottom) : 4 }

    /// One beat of the time signature's lower number, in seconds.
    var beatSeconds: Double { 60.0 / safeTempo * 4.0 / safeBottom }
    var barSeconds: Double { beatSeconds * safeTop }
    private var phaseSeconds: Double { phaseBeats * 60.0 / safeTempo }

    /// The bar (counting from 1) that contains `seconds`.
    func barNumber(atSeconds seconds: Double) -> Int {
        Int(((seconds - phaseSeconds) / barSeconds).rounded(.down)) + 1
    }

    func barStartSeconds(_ bar: Int) -> Double { phaseSeconds + Double(bar - 1) * barSeconds }

    /// Quarter notes from the timeline's zero, which is how a host counts.
    func beats(atSeconds seconds: Double) -> Double { seconds * safeTempo / 60.0 }

    func seconds(atBeat beat: Double) -> Double { beat * 60.0 / safeTempo }

    /// The first beat at or after zero; grid beats count from here.
    var firstBeatSeconds: Double {
        phaseSeconds - (phaseSeconds / beatSeconds).rounded(.down) * beatSeconds
    }

    /// Whether the `index`th beat after `firstBeatSeconds` starts a bar.
    func isBarStart(beatIndex index: Int) -> Bool {
        let fromBarOne = (firstBeatSeconds + Double(index) * beatSeconds - phaseSeconds) / beatSeconds
        let inBar = fromBarOne.truncatingRemainder(dividingBy: safeTop)
        let wrapped = inBar < 0 ? inBar + safeTop : inBar
        return wrapped < 1.0e-3 || safeTop - wrapped < 1.0e-3
    }
}
