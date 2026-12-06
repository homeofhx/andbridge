import Foundation

final class USBMTPBackend {

    private static let initializeLibrary: Void = LIBMTP_Init()
    private let queue = DispatchQueue(label: "hx.AndBridge.usb-mtp", qos: .userInitiated)
    private let devicesChanged: ([String: USBMTPDevice]) -> Void
    private var timer: DispatchSourceTimer?
    private var lastScan: [USBDevice]?
    private var devices: [String: USBMTPDevice] = [:]
    private var session: USBMTPSession?

    init(devicesChanged: @escaping ([String: USBMTPDevice]) -> Void) {
        self.devicesChanged = devicesChanged
    }

    func start() {
        queue.async {
            guard self.timer == nil else { return }
            // Image Capture gets the first chance to discover devices at launch.
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + .milliseconds(750), repeating: .seconds(2), leeway: .milliseconds(300))
            timer.setEventHandler { [weak self] in self?.scan() }
            self.timer = timer
            timer.resume()
        }
    }

    func stop() {
        queue.async {
            self.timer?.cancel()
            self.timer = nil
            self.session = nil
            self.lastScan = nil
            self.devices = [:]
        }
    }

    func refresh() {
        queue.async { self.scan(force: true) }
    }

    func closeSession() {
        queue.async { self.session = nil }
    }

    func perform<Value>(on id: String,
                        cancellation: FileTransferCancellation? = nil,
                        _ operation: @escaping (USBMTPSession) throws -> Value,
                        completion: @escaping (Result<Value, Error>) -> Void) {
        queue.async {
            let result = Result {
                if cancellation?.isCancelled == true { throw FileTransferError.cancelled }
                guard let device = self.devices[id] else { throw MTPServiceError.deviceUnavailable }
                if self.session?.id != id {
                    self.session = nil
                    self.session = try USBMTPSession(device)
                }
                guard let session = self.session else { throw MTPServiceError.deviceUnavailable }
                LIBMTP_Clear_Errorstack(session.handle)
                return try operation(session)
            }
            if case .failure(let error) = result, let failure = error as? USBMTPFailure, failure.lostConnection {
                self.session = nil
                self.scan()
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    private func scan(force: Bool = false) {
        guard timer != nil, let connected = USBDevice.connected(), force || connected != lastScan else { return }
        _ = Self.initializeLibrary
        lastScan = connected
        let devices = discoverUSBMTPDevices(connected)
        if let session = session, devices[session.id] == nil { self.session = nil }
        self.devices = devices
        DispatchQueue.main.async { self.devicesChanged(devices) }
    }

}

final class USBMTPSession {

    let id: String
    let handle: UnsafeMutablePointer<LIBMTP_mtpdevice_t>

    init(_ device: USBMTPDevice) throws {
        var raw = device.raw
        guard let handle = LIBMTP_Open_Raw_Device_Uncached(&raw) else {
            throw USBMTPFailure("Couldn’t open the Android device over USB. Keep it unlocked, close other file transfer apps, then refresh.")
        }
        self.id = device.id
        self.handle = handle
    }

    deinit { LIBMTP_Release_Device(handle) }

    func storageRoots() throws -> [MTPFileNode] {
        guard LIBMTP_Get_Storage(handle, LIBMTP_STORAGE_SORTBY_NOTSORTED) >= 0 else {
            if LIBMTP_Get_Errorstack(handle) != nil { throw failure("Couldn’t read Android storage.") }
            throw MTPServiceError.noStorage
        }
        var roots: [MTPFileNode] = []
        var storage = handle.pointee.storage
        while let current = storage {
            let volume = current.pointee
            let name = volume.StorageDescription.flatMap { String(validatingUTF8: $0) }
            let fallback = volume.next == nil && roots.isEmpty ? "Internal shared storage" : "Storage \(roots.count + 1)"
            roots.append(MTPFileNode(id: "\(id):storage:\(volume.id)",
                                     handle: UInt32.max, storageID: volume.id,
                                     name: name.flatMap { $0.isEmpty ? nil : $0 } ?? fallback,
                                     isFolder: true, isStorageRoot: true, size: nil,
                                     modifiedAt: nil, isLocked: volume.AccessCapability != 0,
                                     parentID: nil, childrenLoaded: false))
            storage = volume.next
        }
        guard !roots.isEmpty else { throw MTPServiceError.noStorage }
        return roots.sorted(by: MTPFileNode.displayOrder)
    }

    func children(of parent: MTPFileNode, cancellation: FileTransferCancellation?) throws -> [MTPFileNode] {
        guard parent.isFolder else { return [] }
        if cancellation?.isCancelled == true { throw FileTransferError.cancelled }
        LIBMTP_Clear_Errorstack(handle)
        var handles: UnsafeMutablePointer<UInt32>?
        let count = LIBMTP_Get_Children(handle, parent.storageID, parent.handle, &handles)
        defer { LIBMTP_FreeMemory(handles) }
        guard count >= 0 else { throw failure("Couldn’t read “\(parent.name)”.") }
        var children: [MTPFileNode] = []
        var firstError: Error?
        for objectID in UnsafeBufferPointer(start: handles, count: Int(count)) {
            if cancellation?.isCancelled == true { throw FileTransferError.cancelled }
            LIBMTP_Clear_Errorstack(handle)
            guard let file = LIBMTP_Get_Filemetadata(handle, objectID) else {
                let error = failure("Couldn’t read a file in “\(parent.name)”.")
                if error.lostConnection { throw error }
                firstError = firstError ?? error
                continue
            }
            defer { LIBMTP_destroy_file_t(file) }
            let info = file.pointee
            let isFolder = info.filetype == LIBMTP_FILETYPE_FOLDER
            let name = info.filename.flatMap { String(validatingUTF8: $0) }
            children.append(MTPFileNode(id: "\(id):\(objectID)", handle: objectID,
                                        storageID: info.storage_id == 0 ? parent.storageID : info.storage_id,
                                        name: name.flatMap { $0.isEmpty ? nil : $0 }
                                            ?? String(format: "Object %08X", objectID),
                                        isFolder: isFolder, size: isFolder ? nil : Int64(exactly: info.filesize),
                                        modifiedAt: info.modificationdate > 0
                                            ? Date(timeIntervalSince1970: TimeInterval(info.modificationdate)) : nil,
                                        isLocked: parent.isLocked, parentID: parent.id, childrenLoaded: !isFolder))
        }
        if children.isEmpty, let firstError = firstError { throw firstError }
        return children.sorted(by: MTPFileNode.displayOrder)
    }

    func createFolder(named name: String, parent: UInt32, storage: UInt32) throws -> UInt32 {
        LIBMTP_Clear_Errorstack(handle)
        var mutableName = name.utf8CString
        let id = mutableName.withUnsafeMutableBufferPointer {
            LIBMTP_Create_Folder(handle, $0.baseAddress, parent, storage)
        }
        guard id != 0, id != UInt32.max else { throw failure("Couldn’t create “\(name)”.") }
        return id
    }

    func checkDestination(_ destination: MTPFileNode) throws {
        guard destination.isFolder, !destination.isLocked, destination.storageID != 0 else {
            throw MTPServiceError.invalidDestination
        }
    }

    func moveOrCopy(_ source: MTPFileNode, into destination: MTPFileNode, copying: Bool) throws {
        try checkDestination(destination)
        guard !source.isStorageRoot, source.handle != 0 else {
            throw MTPServiceError.storageRootMoveUnsupported
        }
        let capability = copying ? LIBMTP_DEVICECAP_CopyObject : LIBMTP_DEVICECAP_MoveObject
        guard LIBMTP_Check_Capability(handle, capability) != 0 else {
            throw copying ? MTPServiceError.mutationUnsupported : MTPServiceError.moveUnsupported
        }
        let parent = destination.isStorageRoot ? 0 : destination.handle
        let status = copying
            ? LIBMTP_Copy_Object(handle, source.handle, destination.storageID, parent)
            : LIBMTP_Move_Object(handle, source.handle, destination.storageID, parent)
        guard status == 0 else {
            throw failure(copying ? "Couldn’t copy “\(source.name)”." : "Couldn’t move “\(source.name)”.")
        }
    }

    func delete(_ item: MTPFileNode) throws {
        guard !item.isStorageRoot, !item.isLocked, item.handle != 0 else { throw MTPServiceError.mutationUnsupported }
        guard LIBMTP_Delete_Object(handle, item.handle) == 0 else { throw failure("Couldn’t delete “\(item.name)”.") }
    }

    func failure(_ message: String) -> USBMTPFailure {
        var error = LIBMTP_Get_Errorstack(handle)
        var lostConnection = false
        var details: [String] = []
        while let entry = error {
            let value = entry.pointee
            if value.errornumber == LIBMTP_ERROR_USB_LAYER || value.errornumber == LIBMTP_ERROR_NO_DEVICE_ATTACHED {
                lostConnection = true
            }
            if let description = value.error_text.flatMap({ String(validatingUTF8: $0) }) {
                details.append(description)
            }
            error = value.next
        }
        LIBMTP_Clear_Errorstack(handle)
        return USBMTPFailure(message, detail: details.first, lostConnection: lostConnection)
    }

}

struct USBMTPFailure: LocalizedError {
    let message: String
    let detail: String?
    let lostConnection: Bool

    init(_ message: String, detail: String? = nil, lostConnection: Bool = false) {
        self.message = message
        self.detail = detail
        self.lostConnection = lostConnection
    }

    var errorDescription: String? { message }
    var failureReason: String? { detail }
}
