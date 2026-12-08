import Foundation

struct ActivationHistory {
    private var recency: [pid_t: Int] = [:]
    private var sequence = 0

    mutating func record(_ pid: pid_t) -> Int {
        sequence += 1
        recency[pid] = sequence
        return sequence
    }

    func recentPids(among livePids: Set<pid_t>, excluding sourcePid: pid_t? = nil) -> [pid_t] {
        livePids.filter { $0 != sourcePid }
            .compactMap { pid in recency[pid].map { (pid: pid, sequence: $0) } }
            .sorted { $0.sequence > $1.sequence }.map(\.pid)
    }
}
