import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// The 44 bytes in front of the samples of our own files: 16 kHz, one channel, 16 bit, nothing else.
enum WAVHeader {
    static let size = 44

    static func bytes(samples: Int) -> [UInt8] {
        // The size fields have 32 bits, enough for 37 hours. A longer file keeps all its samples; only
        // the number in front stays at its highest.
        let data = UInt32(min(samples * 2, Int(UInt32.max) - 37)) & ~1
        var out: [UInt8] = []
        func text(_ s: String) { out += Array(s.utf8) }
        func n32(_ v: UInt32) { for shift in stride(from: 0, to: 32, by: 8) { out.append(UInt8(v >> UInt32(shift) & 255)) } }
        func n16(_ v: UInt16) { out += [UInt8(v & 255), UInt8(v >> 8)] }
        let rate = UInt32(AudioBlock.sampleRate)
        text("RIFF"); n32(data + 36); text("WAVEfmt "); n32(16)
        n16(1); n16(1); n32(rate); n32(rate * 2); n16(2); n16(16)
        text("data"); n32(data)
        return out
    }
}

/// A WAV file that grows while sound comes in. The header in front is refreshed after every second of
/// sound, so after a crash at any moment the file plays up to the last second; every few seconds the
/// bytes are forced onto the disk, so a power cut costs no more than those.
///
/// Belongs to one owner at a time (a recording session), which is why it needs no lock.
final class WAVWriter {
    let url: URL
    /// How many samples are in the file.
    private(set) var samples = 0
    private var fd: Int32
    private var inHeader = 0, onDisk = 0
    private let syncEvery: Int

    /// Fails when the file exists: a recording never writes over another one.
    init(_ url: URL, syncEvery seconds: Double = 5) throws {
        self.url = url
        syncEvery = Int(seconds * Double(AudioBlock.sampleRate))
        fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, SafeFile.fileMode)
        guard fd >= 0 else { throw FileProblem("cannot make", url) }
        do { try refreshHeader() } catch {
            abandon()
            unlink(url.path)
            throw error
        }
        SafeFile.syncFolder(url.deletingLastPathComponent())
    }

    deinit { if fd >= 0 { _ = Foundation.close(fd) } }

    /// When this throws, everything up to the failure is still in the file and `samples` says how much.
    func append(_ new: [Int16]) throws {
        guard fd >= 0 else { throw FileProblem(sentence: "\(url.path) is already closed") }
        let start = WAVHeader.size + samples * 2
        // Both kinds of Mac and Linux on Intel and ARM keep the low byte first, as the format wants it.
        let (written, failure) = new.withUnsafeBytes { Self.put($0, at: start, in: fd) }
        samples += written / 2
        if failure != 0 {
            if written % 2 == 1 { _ = ftruncate(fd, off_t(WAVHeader.size + samples * 2)) }
            throw FileProblem("cannot write to", url, errno: failure)
        }
        if samples - inHeader >= AudioBlock.sampleRate { try refreshHeader() }
        if samples - onDisk >= syncEvery { try sync() }
    }

    func sync() throws {
        guard fd >= 0 else { return }
        if inHeader != samples { try refreshHeader() }
        try Self.flush(fd, url)
        onDisk = samples
    }

    /// Onto the disk itself. On a Mac `fsync` ends in the drive's own memory, which a power cut empties; only
    /// F_FULLFSYNC goes further, and not every drive knows it.
    private static func flush(_ fd: Int32, _ url: URL) throws {
        #if canImport(Darwin)
        if fcntl(fd, F_FULLFSYNC) == 0 { return }
        #endif
        if fsync(fd) != 0 { throw FileProblem("cannot save", url) }
    }

    /// Always closes, also when the last bytes cannot be saved.
    func close() throws {
        defer { abandon() }
        try sync()
    }

    /// Closes without another write, for a disk that no longer takes any.
    func abandon() {
        if fd >= 0 { _ = Foundation.close(fd) }
        fd = -1
    }

    private func refreshHeader() throws {
        let (_, failure) = WAVHeader.bytes(samples: samples).withUnsafeBytes { Self.put($0, at: 0, in: fd) }
        if failure != 0 { throw FileProblem("cannot write to", url, errno: failure) }
        inHeader = samples
    }

    /// Writes all bytes at a place in the file; says how many made it and the system's error, 0 when none.
    fileprivate static func put(_ bytes: UnsafeRawBufferPointer, at offset: Int, in fd: Int32) -> (written: Int, failure: Int32) {
        guard let base = bytes.baseAddress else { return (0, 0) }
        var done = 0
        while done < bytes.count {
            let n = pwrite(fd, base + done, bytes.count - done, off_t(offset + done))
            if n < 0 {
                if errno == EINTR { continue }
                return (done, errno)
            }
            if n == 0 { return (done, ENOSPC) }
            done += n
        }
        return (done, 0)
    }
}

/// Reads WAV files with one channel of 16 bit samples: our own, and the test recordings of a speech model.
public struct WAVReader: Sendable {
    public let url: URL
    public let rate: Int
    /// What a player finds: the number in the header, but never more than there is.
    public let samples: Int
    private let dataStart: Int

    public init(_ url: URL) throws {
        self.url = url
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let length = Int(try file.seekToEnd())
        func read(_ at: Int, _ n: Int) throws -> [UInt8] {
            try file.seek(toOffset: UInt64(at))
            return Array(try file.read(upToCount: n) ?? Data())
        }
        func number(_ b: ArraySlice<UInt8>) -> Int { b.reversed().reduce(0) { $0 << 8 | Int($1) } }
        let bad = FileProblem(sentence: "\(url.path) is not a WAV file with one channel of 16 bit sound")
        let head = try read(0, 12)
        guard head.count == 12, head[0..<4].elementsEqual("RIFF".utf8), head[8..<12].elementsEqual("WAVE".utf8) else { throw bad }

        var at = 12, rate: Int?
        while at + 8 <= length {
            let part = try read(at, 8)
            guard part.count == 8 else { break }
            let size = number(part[4..<8])
            if part[0..<4].elementsEqual("fmt ".utf8) {
                let f = try read(at + 8, 16)
                guard f.count == 16, number(f[0..<2]) == 1, number(f[2..<4]) == 1, number(f[14..<16]) == 16 else { throw bad }
                rate = number(f[4..<8])
            } else if part[0..<4].elementsEqual("data".utf8), let rate {
                self.rate = rate
                dataStart = at + 8
                samples = min(size, length - at - 8) / 2
                return
            }
            at += 8 + size + size % 2
        }
        throw bad
    }

    public var seconds: Double { Double(samples) / Double(rate) }

    public func read(from first: Int = 0, count: Int = .max) throws -> [Int16] {
        let first = min(max(0, first), samples), n = min(max(0, count), samples - first)
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        try file.seek(toOffset: UInt64(dataStart + first * 2))
        let data = try file.read(upToCount: n * 2) ?? Data()
        return data.withUnsafeBytes { raw in
            (0..<raw.count / 2).map { Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self)) }
        }
    }

    /// Makes one of our own files whole after a crash: the header says again what is really there.
    /// Changes nothing when it already does. Returns the number of samples.
    static func repair(_ url: URL) throws -> Int {
        let fd = open(url.path, O_RDWR | O_CLOEXEC)
        guard fd >= 0 else { throw FileProblem("cannot open", url) }
        defer { _ = close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw FileProblem("cannot read", url) }
        let length = Int(info.st_size)

        var old = [UInt8](repeating: 0, count: WAVHeader.size)
        let got = pread(fd, &old, old.count, 0)
        guard got >= 0 else { throw FileProblem("cannot read", url) }
        let samples = max(0, length - WAVHeader.size) / 2
        let right = WAVHeader.bytes(samples: samples)
        // A whole header of another shape is somebody else's file. Half a header, or one of zeros, is
        // what a power cut leaves of ours.
        if got == old.count, old[0..<4].elementsEqual("RIFF".utf8), old[8..<40] != right[8..<40] {
            throw FileProblem(sentence: "\(url.path) was not made by this app and is left as it is")
        }
        let whole = WAVHeader.size + samples * 2
        if length > whole, ftruncate(fd, off_t(whole)) != 0 { throw FileProblem("cannot repair", url) }
        if old != right || length < whole {
            let (_, failure) = right.withUnsafeBytes { WAVWriter.put($0, at: 0, in: fd) }
            if failure != 0 { throw FileProblem("cannot repair", url, errno: failure) }
            if fsync(fd) != 0 { throw FileProblem("cannot repair", url) }
        }
        return samples
    }
}
