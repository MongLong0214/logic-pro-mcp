import Foundation

/// Compile with the production SMF reader and writer. The host pipes bytes,
/// so this utility never resolves a caller-supplied path or opens Logic.
@main
enum ScoreFile {
    static func main() {
        do {
            let bytes = FileHandle.standardInput.readDataToEndOfFile()
            let result: Data
            switch CommandLine.arguments.dropFirst().first {
            case "encode":
                result = try SMFWriter.generatePerformance(
                    JSONDecoder().decode(SMFReader.Performance.self, from: bytes))
            case "decode":
                result = try JSONEncoder().encode(SMFReader.parsePerformance(bytes))
            default: throw SMFReaderError.malformedHeader
            }
            FileHandle.standardOutput.write(result)
        } catch {
            FileHandle.standardError.write(Data("invalid performance\n".utf8))
            exit(1)
        }
    }
}
