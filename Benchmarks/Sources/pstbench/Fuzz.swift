import Foundation
import MAPI

/// Mutation fuzzing of every parsing accessor, seeded from real property values.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

var fuzzCurrentName = ""
var fuzzCurrentInput: Any = Data()
var fuzzCallStarted = Date.distantFuture

func fuzzDescribe(_ v: Any) -> String {
    func hex(_ d: Data) -> String { d.map { String(format: "%02X", $0) }.joined() }
    if let d = v as? Data { return hex(d) }
    if let a = v as? [Data] { return "[" + a.map(hex).joined(separator: ", ") + "]" }
    return "\(v)"
}

func fuzzReportAndExit(_ why: String) -> Never {
    FileHandle.standardError.write("\n\(why) in \(fuzzCurrentName)\ninput: \(fuzzDescribe(fuzzCurrentInput))\n".data(using: .utf8)!)
    exit(2)
}

func installFuzzHandlers() {
    for sig in [SIGTRAP, SIGILL, SIGSEGV, SIGBUS, SIGABRT, SIGFPE] {
        signal(sig) { s in fuzzReportAndExit("CRASH (signal \(s))") }
    }
    let watchdog = Thread {
        while true {
            Thread.sleep(forTimeInterval: 0.5)
            if Date().timeIntervalSince(fuzzCallStarted) > 3 { fuzzReportAndExit("HANG (> 3 s)") }
        }
    }
    watchdog.start()
}

let interestingBytes: [UInt8] = [0x00, 0x01, 0x02, 0x03, 0x04, 0x7F, 0x80, 0xFE, 0xFF]
let interestingWords: [UInt32] = [0, 1, 2, 3, 4, 0xFF, 0x100, 0x7FFF, 0x8000, 0xFFFF, 0x10000, 0x7FFF_FFFF, 0x8000_0000, 0xFFFF_FFFE, 0xFFFF_FFFF]

func mutate(_ input: Data, _ g: inout SplitMix64) -> Data {
    var d = [UInt8](input)
    for _ in 0..<Int.random(in: 1...4, using: &g) {
        switch Int.random(in: 0..<9, using: &g) {
        case 0 where !d.isEmpty: // flip a bit
            let i = Int.random(in: 0..<d.count, using: &g); d[i] ^= UInt8(1) << UInt8.random(in: 0...7, using: &g)
        case 1 where !d.isEmpty: // interesting byte
            d[Int.random(in: 0..<d.count, using: &g)] = interestingBytes.randomElement(using: &g)!
        case 2 where d.count >= 2: // interesting 16-bit value
            let i = Int.random(in: 0...(d.count - 2), using: &g); let w = UInt16(truncatingIfNeeded: interestingWords.randomElement(using: &g)!)
            d[i] = UInt8(w & 0xFF); d[i + 1] = UInt8(w >> 8)
        case 3 where d.count >= 4: // interesting 32-bit value
            let i = Int.random(in: 0...(d.count - 4), using: &g); let w = interestingWords.randomElement(using: &g)!
            for k in 0..<4 { d[i + k] = UInt8((w >> (8 * UInt32(k))) & 0xFF) }
        case 4 where !d.isEmpty: // truncate
            d.removeLast(Int.random(in: 1...d.count, using: &g))
        case 5: // append random bytes
            d += (0..<Int.random(in: 1...16, using: &g)).map { _ in UInt8.random(in: 0...255, using: &g) }
        case 6 where d.count >= 2: // delete a chunk
            let i = Int.random(in: 0..<d.count, using: &g); let n = Int.random(in: 1...min(16, d.count - i), using: &g)
            d.removeSubrange(i..<(i + n))
        case 7 where !d.isEmpty: // duplicate a chunk
            let i = Int.random(in: 0..<d.count, using: &g); let n = Int.random(in: 1...min(32, d.count - i), using: &g)
            d.insert(contentsOf: d[i..<(i + n)], at: i)
        case 8 where !d.isEmpty: // random byte
            d[Int.random(in: 0..<d.count, using: &g)] = UInt8.random(in: 0...255, using: &g)
        default:
            break
        }
    }
    return Data(d)
}

func mutateValue(_ seed: Any, isArray: Bool, _ g: inout SplitMix64) -> Any {
    guard isArray, var array = seed as? [Data] else { return mutate(seed as! Data, &g) }
    switch Int.random(in: 0..<6, using: &g) {
    case 0 where !array.isEmpty: array.removeLast(Int.random(in: 1...array.count, using: &g))
    case 1: array.append(array.randomElement(using: &g) ?? Data())
    case 2: array.append(Data())
    default:
        if !array.isEmpty { let i = Int.random(in: 0..<array.count, using: &g); array[i] = mutate(array[i], &g) }
    }
    return array
}

func runFuzz(objects: [MessageStorage], perTarget: Int) {
    installFuzzHandlers()
    var g = SplitMix64(state: 0x5EED)
    var unseeded: [String] = []
    var execs = 0
    let start = Date()
    // Every distinct real value, for targets with none of their own.
    var pool: [Data] = [], poolSeen = Set<String>()
    for target in fuzzTargets {
        for o in objects {
            guard let v = target.seed(o) else { continue }
            for d in (v as? [Data]) ?? [v as! Data] where poolSeen.insert(fuzzDescribe(d)).inserted { pool.append(d) }
        }
    }
    print("\(pool.count) distinct real values in the shared pool")
    for target in fuzzTargets {
        // Distinct seeds, by bytes.
        var seen = Set<String>(), seeds: [Any] = []
        for o in objects {
            guard let v = target.seed(o) else { continue }
            let key = fuzzDescribe(v)
            if seen.insert(key).inserted { seeds.append(v) }
        }
        if seeds.isEmpty {
            unseeded.append(target.name)
            seeds = pool.map { target.isArray ? [$0, $0] as Any : $0 as Any }
        }
        for i in 0..<perTarget {
            let input = mutateValue(seeds[i % seeds.count], isArray: target.isArray, &g)
            fuzzCurrentName = target.name
            fuzzCurrentInput = input
            fuzzCallStarted = Date()
            _ = target.run(target.build(input))
            fuzzCallStarted = .distantFuture
            execs += 1
        }
        print(String(format: "%-45@ %5d seeds  ok", target.name as NSString, seen.count))
    }
    print("\(execs) executions in \(String(format: "%.1f", Date().timeIntervalSince(start))) s; no crashes or hangs")
    print("Seeded from the shared pool: \(unseeded.joined(separator: ", "))")
}
