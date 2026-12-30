import Foundation
import G3010Kit

do {
    try Command.run(Array(CommandLine.arguments.dropFirst()))
} catch {
    FileHandle.standardError.write(Data("g3010: \(error)\n".utf8))
    exit(EXIT_FAILURE)
}
