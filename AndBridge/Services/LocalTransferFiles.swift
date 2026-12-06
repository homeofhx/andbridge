import Foundation

enum LocalTransferFiles {
    static func totals(for urls: [URL], cancellation: FileTransferCancellation) throws -> (bytes: UInt64, files: Int) {
        var bytes: UInt64 = 0
        var files = 0
        for url in urls {
            guard !cancellation.isCancelled else { throw FileTransferError.cancelled }
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            guard values.isDirectory == true else {
                bytes = bytes.saturatingAdd(UInt64(max(0, values.fileSize ?? 0)))
                files += 1
                continue
            }

            let children = try FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey], options: []
            )
            let nested = try totals(for: children, cancellation: cancellation)
            bytes = bytes.saturatingAdd(nested.bytes)
            files += nested.files
        }
        return (bytes, files)
    }

    static func verifySize(of file: URL, expected: UInt64, named name: String) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        let actual = (attributes[.size] as? NSNumber)?.uint64Value ?? UInt64.max
        guard actual == expected else {
            throw MTPServiceError.incompleteTransfer(name, expected: expected, actual: actual)
        }
    }

    static func restoreModificationDate(_ date: Date?, at file: URL) {
        guard let date = date else { return }
        try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
    }
}
