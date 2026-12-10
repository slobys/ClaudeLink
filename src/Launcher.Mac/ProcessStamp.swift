import Foundation

enum ProcessStamp {
    static func read(_ pid: Int32) -> String? {
        guard pid > 1 else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-x", "-p", String(pid), "-o", "lstart="]
        // A session may change the system time zone while monitoring this process.
        process.environment = ["LC_ALL": "C", "TZ": "UTC0"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let value = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return process.terminationStatus == 0 && !value.isEmpty ? value : nil
    }
}
