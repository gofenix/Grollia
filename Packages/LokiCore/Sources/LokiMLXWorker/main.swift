import Darwin
import Foundation
import LokiMLXEngine

// Preserve a private protocol descriptor. Library print()/printf() diagnostics
// must never become JSON frames on the parent's pipe.
let descriptor = dup(STDOUT_FILENO)
guard descriptor >= 0, dup2(STDERR_FILENO, STDOUT_FILENO) >= 0 else { exit(EXIT_FAILURE) }
// Keep stdin independent of the cooperative pool and leave the main queue
// available to Foundation while the model loads.
DispatchQueue(label: "Loki.MLX.requests").async {
  let server = WorkerServer(output: FileHandle(fileDescriptor: descriptor, closeOnDealloc: true))
  while let line = readLine() {
    server.submit(line)
  }
  // On parent EOF do not wait for Metal or a pending job.
  _exit(EXIT_SUCCESS)
}
dispatchMain()
