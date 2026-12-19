@main
struct CPUAccountingTests {
    static func main() {
        var cpu = CPUAccounting()
        for _ in 0..<1000 { cpu.user(1, on: 0, nice: false) }
        cpu.user(1000, on: 1, nice: true)
        cpu.interrupt(1000)
        cpu.idle(1000)
        let rows = cpu.counters(now: 4000, frequency: 1000, cpus: 3, aggregate: false)
        let sum = cpu.counters(now: 4000, frequency: 1000, cpus: 3, aggregate: true)
        for i in 0..<5 {
            precondition(sum[i] == rows[i] + rows[i + 5] + rows[i + 10])
        }
        precondition(rows[0] == 127 && rows[1] == 0 && rows[2] == 127)
        precondition(rows[3] == 127 && rows[4] == 127)
        precondition(rows[6] == 127 && rows[9] == 381 && rows[14] == 508)
        var parallel = CPUAccounting()
        parallel.user(1000, on: 1, nice: false)
        parallel.system(500, on: 1)
        let worker = parallel.counters(now: 2000, frequency: 1000, cpus: 2,
                                       aggregate: false)
        precondition(worker[5] == 127 && worker[7] == 63 && worker[9] == 63)
        parallel.interrupt(250, on: 1)
        let charged = parallel.counters(now: 2000, frequency: 1000, cpus: 2, aggregate: false)
        precondition(charged[3] == 0 && charged[7] == 63 && charged[8] == 31 && charged[9] == 31)
        var transfer = CPUAccounting()
        precondition(transfer.handoff(roundTrip: 1000, service: 850) == 150)
        precondition(transfer.handoff(roundTrip: 1000, service: 1001) == 0)
        transfer.system(1851, on: 1)
        let split = transfer.counters(now: 2000, frequency: 1000, cpus: 2, aggregate: false)
        precondition(split[2] == 0 && split[4] == 254 && split[7] == 235 && split[9] == 18)
        precondition(sum[4] == 1016)
        cpu.update(4999, frequency: 1000, runnable: 2)
        precondition(cpu.load[0] == 0)
        cpu.update(5000, frequency: 1000, runnable: 2)
        precondition(cpu.load[0] == 328 && cpu.load[1] == 68 && cpu.load[2] == 24)
        cpu.update(10000, frequency: 1000, runnable: 0)
        precondition(cpu.load[0] == 301 && cpu.load[1] == 66 && cpu.load[2] == 23)

        var window = CPUAccounting.Window(at: 0)
        window.charge(until: 1000, ticks: 500, hz: 1000)
        precondition(window.percent(at: 1000, hz: 1000) == 1024)
        precondition(window.percent(at: 2000, hz: 1000) == 512)
        precondition(window.percent(at: 11000, hz: 1000) == 0)
        window.charge(until: 25000, ticks: 10000, hz: 1000)
        precondition(window.percent(at: 25000, hz: 1000) == 2048)
        precondition(window.percent(at: 26000, hz: 1000) == 1843)
        precondition(window.percent(at: 35000, hz: 1000) == 0)
        print("Per-CPU counters, load samples and ULE runtime decay passed")
    }
}
