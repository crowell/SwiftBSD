// Accumulate hardware ticks before scaling to FreeBSD statclock ticks.
struct CPUAccounting {
    static let scale: UInt64 = 2048
    static let statHz: UInt64 = 127
    private struct Core {
        var user: UInt64 = 0
        var nice: UInt64 = 0
        var system: UInt64 = 0
        var interrupts: UInt64 = 0
    }
    private var cores = InlineArray<4, Core>(repeating: Core())
    private var waiting: UInt64 = 0
    var lastPID: UInt64 = 0

    mutating func user(_ ticks: UInt64, on cpu: Int, nice: Bool) {
        if nice { cores[cpu].nice &+= ticks }
        else { cores[cpu].user &+= ticks }
    }

    // APs charge both bounded batches and ordinary trap handling. The
    // boot CPU reports idle time while waiting for the dispatch reply.
    mutating func system(_ ticks: UInt64, on cpu: Int) { cores[cpu].system &+= ticks }

    mutating func idle(_ ticks: UInt64) { waiting &+= ticks }

    // CPU 0 was waiting for the entire round trip. The requesting
    // thread was waiting only outside the AP handler's measured interval.
    mutating func handoff(roundTrip: UInt64, service: UInt64) -> UInt64 {
        idle(roundTrip)
        return roundTrip - min(service, roundTrip)
    }

    mutating func interrupt(_ ticks: UInt64, on cpu: Int = 0) {
        cores[cpu].interrupts &+= ticks
    }

    // Workers park between rounds. Their completed kernel batches count as
    // system time on the CPU that actually executed them.
    func counters(now: UInt64, frequency: UInt64, cpus: Int, aggregate: Bool)
        -> InlineArray<20, UInt64> {
        var result = InlineArray<20, UInt64>(repeating: 0)
        guard frequency > 0 else { return result }
        func convert(_ ticks: UInt64) -> UInt64 {
            (ticks / frequency) &* Self.statHz &+ (ticks % frequency) * Self.statHz / frequency
        }
        for i in 0..<cpus {
            let core = cores[i]
            let offset = aggregate ? 0 : i * 5
            let other = now - min(now, core.user &+ core.nice)
            let idle = i == 0 ? min(waiting, other) : other - min(core.system &+ core.interrupts, other)
            let intr = min(core.interrupts, other - idle)
            result[offset] &+= convert(core.user)
            result[offset + 1] &+= convert(core.nice)
            result[offset + 2] &+= convert(other - idle - intr)
            result[offset + 3] &+= convert(intr)
            result[offset + 4] &+= convert(idle)
        }
        return result
    }

    // kern_synch.c uses exp(-5 / period) in 11-bit fixed point.
    private var sample: UInt64 = 0
    private(set) var load = InlineArray<3, UInt64>(repeating: 0)

    func due(_ uptime: UInt64, frequency: UInt64) -> Bool {
        uptime &- sample >= 5 * frequency && frequency > 0
    }

    mutating func update(_ uptime: UInt64, frequency: UInt64, runnable: Int) {
        guard due(uptime, frequency: frequency) else { return }
        let rate = 5 * frequency
        let steps = (uptime &- sample) / rate
        sample &+= steps * rate
        let demand = UInt64(runnable) * Self.scale
        for i in 0..<3 {
            let decay: UInt64 = i == 0 ? 1884 : i == 1 ? 2014 : 2036
            for _ in 0..<steps {
                let next = (load[i] * decay + demand * (Self.scale - decay)) >> 11
                if next == load[i] { break }
                load[i] = next
            }
        }
    }

    // ULE sched_pctcpu_update retains ten seconds once the window
    // reaches eleven. Ten seconds asleep clears all previous history.
    struct Window {
        private var start: UInt64
        private(set) var last: UInt64
        private var busy: UInt64 = 0

        init(at tick: UInt64) { start = tick; last = tick }

        private mutating func advance(_ now: UInt64, running: Bool, hz: UInt64) {
            let delta = now &- last
            let target = 10 * hz
            if delta >= target {
                start = now &- target
                busy = running ? target : 0
            } else {
                if now &- start >= 11 * hz {
                    let span = max(1, last &- start)
                    busy = (busy * 1024 / span) * (target - delta) / 1024
                    start = now &- target
                }
                if running { busy &+= delta }
            }
            last = now
        }

        mutating func charge(until end: UInt64, ticks: UInt64, hz: UInt64) {
            if end &- last > ticks { advance(end &- ticks, running: false, hz: hz) }
            advance(end, running: true, hz: hz)
        }

        func percent(at now: UInt64, hz: UInt64) -> UInt64 {
            var state = self
            state.advance(now, running: false, hz: hz)
            let length = max(1, now &- state.start)
            return (state.busy * CPUAccounting.scale + length / 2) / length
        }
    }
}
