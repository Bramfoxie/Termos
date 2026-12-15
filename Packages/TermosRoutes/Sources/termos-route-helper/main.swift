import Darwin
import TermosRouteHelperKit

// Started as root by the app through the system administrator prompt, with standard input and
// output on a socket that only the app holds. It serves until the app goes away, then removes
// every route it added.
guard CommandLine.arguments.count == 2, CommandLine.arguments[1] == "--serve" else { exit(64) }
guard HelperProcess.becomeRoot() else { exit(77) }
HelperProcess.closeInheritedDescriptors()
let parent = getppid()
guard parent > 1 else { exit(0) }
let ending = HelperRunLoop.run(input: 0, output: 1, helper: RouteHelper(backend: SystemRouteBackend()), parent: parent)
exit(ending == .badInput ? 2 : 0)
