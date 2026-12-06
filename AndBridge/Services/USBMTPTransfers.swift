import Foundation

extension USBMTPSession {
    func upload(_ urls: [URL],
                into destination: MTPFileNode,
                cancellation: FileTransferCancellation,
                progress: @escaping (FileTransferProgress) -> Void) throws {
        try checkDestination(destination)
        let scopedURLs = urls.filter { $0.startAccessingSecurityScopedResource() }
        defer { scopedURLs.forEach { $0.stopAccessingSecurityScopedResource() } }
        let totals = try LocalTransferFiles.totals(for: urls, cancellation: cancellation)
        let tracker = TransferProgressTracker(totalBytes: totals.bytes, totalFiles: totals.files) { value in
            DispatchQueue.main.async { progress(value) }
        }
        for url in urls {
            try upload(url, parent: destination.handle, storage: destination.storageID,
                       cancellation: cancellation, progress: tracker)
        }
    }

    private func upload(_ url: URL,
                        parent: UInt32,
                        storage: UInt32,
                        cancellation: FileTransferCancellation,
                        progress: TransferProgressTracker) throws {
        guard !cancellation.isCancelled else { throw FileTransferError.cancelled }
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
        let name = url.lastPathComponent
        if values.isDirectory == true {
            let children = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            let folder = try createFolder(named: name, parent: parent, storage: storage)
            for child in children {
                try upload(child, parent: folder, storage: storage, cancellation: cancellation, progress: progress)
            }
            return
        }

        guard let size = values.fileSize, size >= 0 else { throw MTPServiceError.unknownFileSize(name) }
        let source = try FileHandle(forReadingFrom: url)
        defer { source.closeFile() }
        guard let file = LIBMTP_new_file_t() else { throw MTPServiceError.invalidDeviceResponse }
        defer { LIBMTP_destroy_file_t(file) }
        file.pointee.filename = strdup(name)
        guard file.pointee.filename != nil else { throw MTPServiceError.invalidDeviceResponse }
        file.pointee.parent_id = parent
        file.pointee.storage_id = storage
        file.pointee.filesize = UInt64(size)
        file.pointee.filetype = LIBMTP_FILETYPE_UNKNOWN
        file.pointee.modificationdate = Int(values.contentModificationDate?.timeIntervalSince1970 ?? 0)

        LIBMTP_Clear_Errorstack(handle)
        let transfer = USBMTPTransferProgress(size: UInt64(size), cancellation: cancellation, tracker: progress)
        let status = withExtendedLifetime(transfer) {
            LIBMTP_Send_File_From_File_Descriptor(handle, source.fileDescriptor, file,
                                                  usbMTPProgress, Unmanaged.passUnretained(transfer).toOpaque())
        }
        guard status == 0 else {
            let error = failure("Couldn’t upload “\(name)”.")
            let itemID = file.pointee.item_id
            if !error.lostConnection, itemID != 0, itemID != UInt32.max {
                LIBMTP_Delete_Object(handle, itemID)
            }
            if cancellation.isCancelled && !error.lostConnection { throw FileTransferError.cancelled }
            throw error
        }
        transfer.finish()
    }

    func download(_ request: PendingExport) throws {
        let item = request.item
        let destination = request.destinationURL
        let cancellation = request.cancellation
        guard !item.isStorageRoot else { throw MTPServiceError.deviceUnavailable }
        let hasScope = destination.startAccessingSecurityScopedResource()
        defer { if hasScope { destination.stopAccessingSecurityScopedResource() } }
        let files = FileManager.default
        guard !files.fileExists(atPath: destination.path) else {
            throw MTPServiceError.destinationAlreadyExists(destination.lastPathComponent)
        }
        var plan = ExportPlan()
        try prepareDownload(item, plan: &plan, cancellation: cancellation)
        let tracker = TransferProgressTracker(totalBytes: plan.totalBytes, totalFiles: plan.totalFiles) { value in
            DispatchQueue.main.async { request.progress(value) }
        }
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(".AndBridge-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: staging) }
        let payload = staging.appendingPathComponent("payload", isDirectory: item.isFolder)
        try download(item, to: payload, plan: plan, cancellation: cancellation, progress: tracker)
        guard !cancellation.isCancelled else { throw FileTransferError.cancelled }
        // Finder coordinates file promise destinations. Move the completed item into place directly.
        try files.moveItem(at: payload, to: destination)
    }

    private func prepareDownload(_ item: MTPFileNode,
                                 plan: inout ExportPlan,
                                 cancellation: FileTransferCancellation) throws {
        guard !cancellation.isCancelled else { throw FileTransferError.cancelled }
        if item.isFolder {
            guard plan.childrenByNodeID[item.id] == nil else { throw MTPServiceError.invalidDeviceResponse }
            let entries = try children(of: item, cancellation: cancellation)
            plan.childrenByNodeID[item.id] = entries
            for child in entries {
                guard !child.name.isEmpty, child.name != ".", child.name != "..",
                      !child.name.contains("/"), !child.name.contains("\0") else {
                    throw MTPServiceError.invalidDeviceResponse
                }
                try prepareDownload(child, plan: &plan, cancellation: cancellation)
            }
        } else {
            guard let size = item.size, size >= 0 else { throw MTPServiceError.unknownFileSize(item.name) }
            plan.includeFile(item, size: UInt64(size))
        }
    }

    private func download(_ item: MTPFileNode,
                          to url: URL,
                          plan: ExportPlan,
                          cancellation: FileTransferCancellation,
                          progress: TransferProgressTracker) throws {
        guard !cancellation.isCancelled else { throw FileTransferError.cancelled }
        let files = FileManager.default
        guard !files.fileExists(atPath: url.path) else {
            throw MTPServiceError.destinationAlreadyExists(item.name)
        }
        if item.isFolder {
            try files.createDirectory(at: url, withIntermediateDirectories: false)
            for child in plan.childrenByNodeID[item.id] ?? [] {
                try download(child, to: url.appendingPathComponent(child.name, isDirectory: child.isFolder),
                             plan: plan, cancellation: cancellation, progress: progress)
            }
            return
        }

        guard let size = plan.sizesByNodeID[item.id] else { throw MTPServiceError.unknownFileSize(item.name) }
        guard files.createFile(atPath: url.path, contents: nil) else {
            throw MTPServiceError.cannotCreateDestination(item.name)
        }
        let destination = try FileHandle(forWritingTo: url)
        defer { destination.closeFile() }
        LIBMTP_Clear_Errorstack(handle)
        let transfer = USBMTPTransferProgress(size: size, cancellation: cancellation, tracker: progress)
        let status = withExtendedLifetime(transfer) {
            LIBMTP_Get_File_To_File_Descriptor(handle, item.handle, destination.fileDescriptor,
                                               usbMTPProgress, Unmanaged.passUnretained(transfer).toOpaque())
        }
        guard status == 0 else {
            let error = failure("Couldn’t download “\(item.name)”.")
            if cancellation.isCancelled && !error.lostConnection { throw FileTransferError.cancelled }
            throw error
        }
        try LocalTransferFiles.verifySize(of: url, expected: size, named: item.name)
        LocalTransferFiles.restoreModificationDate(item.modifiedAt, at: url)
        transfer.finish()
    }
}

private final class USBMTPTransferProgress {
    let cancellation: FileTransferCancellation
    private let size: UInt64
    private let tracker: TransferProgressTracker
    private var reported: UInt64 = 0
    private var lastUpdate: UInt64 = 0

    init(size: UInt64, cancellation: FileTransferCancellation, tracker: TransferProgressTracker) {
        self.size = size
        self.cancellation = cancellation
        self.tracker = tracker
    }

    func update(_ bytes: UInt64) {
        let now = DispatchTime.now().uptimeNanoseconds
        let completed = min(size, bytes)
        guard now - lastUpdate >= 80_000_000, completed > reported else { return }
        tracker.advance(bytes: completed - reported)
        reported = completed
        lastUpdate = now
    }

    func finish() {
        tracker.advance(bytes: size - reported, completesFile: true)
    }
}

private let usbMTPProgress: LIBMTP_progressfunc_t = { bytes, _, context in
    guard let context = context else { return 0 }
    let transfer = Unmanaged<USBMTPTransferProgress>.fromOpaque(context).takeUnretainedValue()
    guard !transfer.cancellation.isCancelled else { return 1 }
    transfer.update(bytes)
    return 0
}
