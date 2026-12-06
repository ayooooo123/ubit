import Foundation
import AppKit

if CLIRunner.shouldRunCLI(arguments: CommandLine.arguments) {
    // `ubit capture` needs a live application loop on the main thread for its
    // WebKit capture window; every other CLI command blocks on a semaphore.
    if CLIRunner.needsAppRunLoop(arguments: CommandLine.arguments) {
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            let delegate = UBitAppDelegate()
            app.delegate = delegate
            Task { @MainActor in
                let code = await CLIRunner.run(arguments: CommandLine.arguments)
                app.stop(app)
                exit(code)
            }
            app.run()
            exit(0)
        }
    } else {
        let sema = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var exitCode: Int32 = 0
        Task {
            exitCode = await CLIRunner.run(arguments: CommandLine.arguments)
            sema.signal()
        }
        sema.wait()
        exit(exitCode)
    }
} else {
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        let delegate = UBitAppDelegate()
        app.delegate = delegate
        app.run()
    }
}
