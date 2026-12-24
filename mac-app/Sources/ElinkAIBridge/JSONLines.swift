import Foundation

/// 分块读取 JSONL 日志。单个日志可达几十 MB，整份读成字符串再拆行会占几倍内存。
enum JSONLines {
    /// 从 `offset` 起逐行回调，返回最后一个换行符之后的偏移量，供下次续读。
    ///
    /// `containing` 不为空时，只回调含有其中任一片段的行，省掉其余行的 JSON 解析。
    /// 文件可能正在被写入，结尾没有换行符的那一行以 `complete == false` 回调。
    @discardableResult
    static func read(_ file: URL, from offset: UInt64 = 0, containing needles: [String] = [],
                     chunkSize: Int = 1 << 20,
                     _ body: (_ line: Data, _ complete: Bool) throws -> Void) throws -> UInt64 {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        let needles = needles.map { Array($0.utf8) }
        func emit(_ line: UnsafeRawBufferPointer, complete: Bool = true) throws {
            guard let base = line.baseAddress, !line.isEmpty else { return }
            guard needles.isEmpty || needles.contains(where: { memmem(base, line.count, $0, $0.count) != nil }) else { return }
            try body(Data(bytes: base, count: line.count), complete)
        }
        var end = offset
        var carry = Data()
        var finished = false
        while !finished {
            try autoreleasepool {
                guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else {
                    finished = true
                    return
                }
                try chunk.withUnsafeBytes { bytes in
                    var start = 0
                    while start < bytes.count,
                          let found = memchr(bytes.baseAddress! + start, 0x0A, bytes.count - start) {
                        let newline = UnsafeRawPointer(found) - bytes.baseAddress!
                        let line = UnsafeRawBufferPointer(rebasing: bytes[start..<newline])
                        if carry.isEmpty {
                            try emit(line)
                        } else {
                            end += UInt64(carry.count)
                            carry.append(contentsOf: line)
                            try carry.withUnsafeBytes { try emit($0) }
                            carry = Data()
                        }
                        end += UInt64(line.count) + 1
                        start = newline + 1
                    }
                    carry.append(contentsOf: bytes[start...])
                }
            }
        }
        try autoreleasepool { try carry.withUnsafeBytes { try emit($0, complete: false) } }
        return end
    }

    /// 严格解码。重建历史时，损坏的用量行必须让整次扫描失败，不能悄悄少算。
    static func text(_ line: Data) throws -> String {
        guard let text = String(data: line, encoding: .utf8) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        return text
    }

    /// 文件编号和大小。编号变了说明同一路径换成了另一个文件。
    static func identity(of file: URL) -> (number: UInt64, size: UInt64)? {
        var info = stat()
        guard stat(file.path, &info) == 0 else { return nil }
        return (UInt64(info.st_ino), UInt64(info.st_size))
    }
}
