#if os(macOS)
import StallSampling
#endif

struct StallMainThreadStack: Codable, Equatable, Sendable {
    struct Image: Codable, Hashable, Sendable {
        var name: String
        var uuid: String
    }

    var images: [Image]

    // Each pair is an image index and an offset from its Mach-O header. An index of -1
    // carries the address of executable code outside any known Mach-O image.
    struct Frame: Codable, Equatable, Sendable {
        var imageIndex: Int
        var offset: UInt64

        init(imageIndex: Int, offset: UInt64) {
            self.imageIndex = imageIndex
            self.offset = offset
        }

        init(from decoder: Decoder) throws {
            var pair = try decoder.unkeyedContainer()
            imageIndex = try pair.decode(Int.self)
            offset = try pair.decode(UInt64.self)
            guard pair.isAtEnd else {
                throw DecodingError.dataCorruptedError(in: pair, debugDescription: "Expected a stack frame pair")
            }
        }

        func encode(to encoder: Encoder) throws {
            var pair = encoder.unkeyedContainer()
            try pair.encode(imageIndex)
            try pair.encode(offset)
        }
    }

    var frames: [Frame]
}

/// The recorder creates this on the main thread, then only its watcher uses the address buffer.
final class MainThreadSampler: @unchecked Sendable {
    #if os(macOS)
    private let target = stall_main_thread()

    func cpuMicroseconds() -> UInt64? {
        var elapsed: UInt64 = 0
        return stall_thread_cpu_microseconds(target, &elapsed) ? elapsed : nil
    }
    #else
    func cpuMicroseconds() -> UInt64? { nil }
    #endif

    #if os(macOS) && arch(arm64)
    private let addresses = UnsafeMutablePointer<UInt>.allocate(capacity: Int(stall_max_frames))

    init() {
        addresses.initialize(repeating: 0, count: Int(stall_max_frames))
    }

    deinit {
        addresses.deallocate()
    }

    func capture() -> Int {
        Int(stall_sample_thread(target, addresses))
    }

    func resolve(_ count: Int) -> StallMainThreadStack? {
        guard count > 0 else { return nil }
        var images: [StallMainThreadStack.Image] = []
        var indexes: [StallMainThreadStack.Image: Int] = [:]
        var frames: [StallMainThreadStack.Frame] = []

        for i in 0..<count {
            let address = addresses[i]
            var resolved = stall_image_t()
            guard stall_image_at(address, &resolved) else { return nil }
            if resolved.base == 0 {
                frames.append(.init(imageIndex: -1, offset: UInt64(address)))
                continue
            }

            let name = withUnsafeBytes(of: &resolved.name) { String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self)) }
            let uuid = withUnsafeBytes(of: &resolved.uuid) { String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self)) }
            let image = StallMainThreadStack.Image(name: name, uuid: uuid)
            let index: Int
            if let existing = indexes[image] {
                index = existing
            } else {
                index = images.count
                images.append(image)
                indexes[image] = index
            }
            frames.append(.init(imageIndex: index, offset: UInt64(address - resolved.base)))
        }
        return StallMainThreadStack(images: images, frames: frames)
    }
    #else
    func capture() -> Int { 0 }
    func resolve(_ count: Int) -> StallMainThreadStack? { nil }
    #endif
}
