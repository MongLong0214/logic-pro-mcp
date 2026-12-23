import Foundation

/// A MIDI file the caller names for `midi.import_file`.
///
/// Logic never sees the caller's path: its file dialog is only ever pointed at the server's own folder. The file is
/// opened once, read once into memory and checked there; those very bytes are what is copied and imported, so a file
/// that changes meanwhile changes nothing.
struct CallerMIDIFile {
    struct Refusal: Error, Equatable { let reason: String }

    static let limit = 10 * 1024 * 1024

    let data: Data
    let trackCount: Int
    let noteCount: Int

    static func read(_ path: String) -> Result<CallerMIDIFile, Refusal> {
        func no(_ reason: String) -> Result<CallerMIDIFile, Refusal> { .failure(Refusal(reason: reason)) }
        guard path.hasPrefix("/"), ["mid", "midi"].contains((path as NSString).pathExtension.lowercased()) else {
            return no("must be an absolute path to a .mid or .midi file")
        }
        // O_NONBLOCK: a pipe with a harmless name must not hold the request.
        let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { return no("could not be opened: \(String(cString: strerror(errno)))") }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return no("is not a regular file") }
        guard info.st_size <= Int64(limit) else { return no("is larger than \(limit / 1024 / 1024) MB") }
        guard let bytes = try? FileHandle(fileDescriptor: descriptor, closeOnDealloc: false).read(upToCount: limit + 1) else {
            return no("is empty or could not be read")
        }
        guard bytes.count <= limit else { return no("is larger than \(limit / 1024 / 1024) MB") }
        do {
            let file = try SMFReader.parseDocument(bytes)
            return .success(CallerMIDIFile(data: bytes, trackCount: file.trackCount, noteCount: file.notes.count))
        } catch {
            return no("is not a Standard MIDI File this server can read (\(error))")
        }
    }
}
