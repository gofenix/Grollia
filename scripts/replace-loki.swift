// Called by release.sh after signature checks. Stage and destination share a volume.
import AppKit
import Darwin

let source = CommandLine.arguments[1]
let destination = CommandLine.arguments[2]
let current = NSRunningApplication.runningApplications(withBundleIdentifier: "com.gofenix.Grollia")
guard current.allSatisfy({ $0.bundleURL?.path == destination }) else {
    fputs("Quit the separate development build before installing Loki.\n", stderr)
    exit(1)
}
for app in current { app.terminate() }
let deadline = Date().addingTimeInterval(30)
// A command-line AppKit process can retain a stale isTerminated value.
while current.contains(where: { kill($0.processIdentifier, 0) == 0 || errno != ESRCH }) {
    guard Date() < deadline else {
        fputs("Loki is still running. Installation cancelled.\n", stderr)
        exit(1)
    }
    RunLoop.current.run(until: Date().addingTimeInterval(0.1))
}
let flags = FileManager.default.fileExists(atPath: destination) ? RENAME_SWAP : RENAME_EXCL
guard renamex_np(source, destination, UInt32(flags)) == 0 else {
    perror("Could not install Loki")
    exit(1)
}
