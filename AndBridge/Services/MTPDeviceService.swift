import AppKit
import Foundation
import ImageCaptureCore

final class MTPDeviceService: NSObject {

    var onDevicesChanged: (([MTPDevice]) -> Void)?
    var onContentsChanged: ((String, [MTPFileNode]) -> Void)?
    var onLoadingChanged: ((String, String) -> Void)?
    var onError: ((String?, String) -> Void)?

    private let browser = ICDeviceBrowser()
    private lazy var usbBackend = USBMTPBackend { [weak self] devices in self?.updateUSBDevices(devices) }
    private var isRunning = false
    private var usbDevices: [String: USBMTPDevice] = [:]
    private var usbStorageRequest: UUID?
    private var activeUSBDeviceID: String?
    var camerasByID: [String: ICCameraDevice] = [:]
    var rootsByDeviceID: [String: [MTPFileNode]] = [:]
    var mtpEnumerationTokens: [String: UUID] = [:]
    var rawMTPDeviceIDs = Set<String>()
    var selectedDeviceID: String?
    lazy var imageCaptureTransport = ImageCaptureMTPTransport { [weak self] camera in
        let id = imageCaptureDeviceID(for: camera)
        return self?.selectedDeviceID == id && self?.camerasByID[id] === camera
    }
    private lazy var imageCaptureTransfers = ImageCaptureMTPTransfers(transport: imageCaptureTransport) {
        [weak self] parent, deviceID, cancellation, completion in
        guard let self = self else {
            completion(.failure(MTPServiceError.deviceUnavailable))
            return
        }
        self.loadChildren(of: parent, on: deviceID, cancellation: cancellation, completion: completion)
    }
    private var pendingExports: [PendingExport] = []
    private var isExportInProgress = false

    override init() {
        super.init()
        browser.delegate = self
    }

    // MARK: - Device lifecycle and browsing

    func start() {
        guard !isRunning else { return }
        isRunning = true
        browser.start()
        usbBackend.start()
    }

    func stop() {
        isRunning = false
        browser.stop()
        usbBackend.stop()
        if selectedDeviceID.flatMap({ usbDevices[$0] }) != nil { selectedDeviceID = nil }
        usbDevices.removeAll()
        usbStorageRequest = nil
        activeUSBDeviceID = nil
    }

    func refreshDevices() {
        guard isRunning else {
            start()
            return
        }

        if !browser.isBrowsing { browser.start() }
        for case let camera as ICCameraDevice in browser.devices ?? [] where isAndroidMTPCandidate(camera) {
            camera.delegate = self
            camerasByID[imageCaptureDeviceID(for: camera)] = camera
        }
        publishDevices()
        usbBackend.refresh()
    }

    func selectDevice(withID id: String) {
        let camera = camerasByID[id]
        guard camera != nil || usbDevices[id] != nil else {
            onError?(id, "The device is no longer connected.")
            return
        }

        let previousUSB = selectedDeviceID.flatMap { usbDevices[$0] }
        if let oldID = selectedDeviceID, oldID != id {
            if let oldCamera = camerasByID[oldID], oldCamera.hasOpenSession { oldCamera.requestCloseSession() }
            if previousUSB != nil { usbBackend.closeSession() }
            activeUSBDeviceID = nil
        }

        selectedDeviceID = id
        if let previousUSB = previousUSB, previousUSB.id != id,
           camerasByID.values.contains(where: { matches($0, usb: previousUSB) }) {
            publishDevices()
        }
        guard let camera = camera else {
            refreshUSBStorage(on: id)
            return
        }

        camera.delegate = self
        onLoadingChanged?(id, "Opening \(camera.name ?? "device")...")

        if let roots = rootsByDeviceID[id] { onContentsChanged?(id, roots) }

        if !camera.hasOpenSession {
            camera.requestOpenSession()
        } else if rootsByDeviceID[id] == nil {
            beginMTPFileEnumeration(on: camera)
        }
    }

    func refreshFiles(on deviceID: String) {
        if selectedDeviceID == deviceID, usbDevices[deviceID] != nil {
            refreshUSBStorage(on: deviceID)
            return
        }
        guard selectedDeviceID == deviceID,
            let camera = camerasByID[deviceID]
        else {
            onError?(deviceID, "The device is no longer connected.")
            return
        }
        guard camera.hasOpenSession else {
            onError?(deviceID, MTPServiceError.deviceUnavailable.localizedDescription)
            return
        }

        // Invalidate both a completed catalog token and any in-flight enumeration.
        // Its callbacks check the token before publishing, so an older refresh can't replace the newer file tree.
        rootsByDeviceID.removeValue(forKey: deviceID)
        mtpEnumerationTokens.removeValue(forKey: deviceID)
        beginMTPFileEnumeration(on: camera)
    }

    func loadChildren(of parent: MTPFileNode,
                      on deviceID: String,
                      cancellation: FileTransferCancellation? = nil,
                      completion: @escaping (Result<[MTPFileNode], Error>) -> Void) {
        if usbDevices[deviceID] != nil {
            usbBackend.perform(on: deviceID, cancellation: cancellation, {
                try $0.children(of: parent, cancellation: cancellation)
            }, completion: completion)
            return
        }
        guard let camera = camerasByID[deviceID], camera.hasOpenSession else {
            completion(.failure(MTPServiceError.deviceUnavailable))
            return
        }
        guard rawMTPDeviceIDs.contains(deviceID), parent.isFolder else {
            completion(.success(parent.children))
            return
        }

        let parentHandle = parent.isStorageRoot ? UInt32.max : parent.handle
        requestObjectHandles(storageID: parent.storageID,
                             parentHandle: parentHandle,
                             on: camera,
                             cancellation: cancellation) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let handles):
                self.requestObjectInfos(handles: handles,
                                        index: 0,
                                        parentID: parent.id,
                                        fallbackStorageID: parent.storageID,
                                        nodes: [],
                                        firstError: nil,
                                        on: camera,
                                        cancellation: cancellation,
                                        completion: completion)
            }
        }
    }

    // MARK: - File operations

    func move(item source: MTPFileNode,
              into destination: MTPFileNode,
              on deviceID: String,
              completion: @escaping (Result<Void, Error>) -> Void) {
        if usbDevices[deviceID] != nil {
            usbBackend.perform(on: deviceID, {
                try $0.moveOrCopy(source, into: destination, copying: false)
            }, completion: completion)
            return
        }
        guard let camera = camerasByID[deviceID], camera.hasOpenSession else {
            completion(.failure(MTPServiceError.deviceUnavailable))
            return
        }
        guard camera.capabilities.contains(ICDeviceCapability.cameraDeviceCanAcceptPTPCommands.rawValue)
        else {
            completion(.failure(MTPServiceError.moveUnsupported))
            return
        }
        guard source.handle != 0,
            !source.isStorageRoot,
            destination.isFolder,
            !destination.isLocked
        else {
            completion(.failure(MTPServiceError.storageRootMoveUnsupported))
            return
        }

        let storageID = destination.storageID
        guard storageID != 0 else {
            completion(.failure(MTPServiceError.invalidDeviceResponse))
            return
        }
        imageCaptureTransport.sendCommand(operationCode: MTPOperation.moveObject,
                                          parameters: [source.handle, storageID, moveOrCopyParentHandle(for: destination)],
                                          on: camera) { result in
            completion(result.map { _ in () })
        }
    }

    func createFolder(named name: String,
                      in destination: MTPFileNode,
                      on deviceID: String,
                      completion: @escaping (Result<Void, Error>) -> Void) {
        if usbDevices[deviceID] != nil {
            usbBackend.perform(on: deviceID, { session in
                try session.checkDestination(destination)
                _ = try session.createFolder(named: name, parent: destination.handle, storage: destination.storageID)
            }, completion: completion)
            return
        }
        guard
            let camera = writableCamera(for: deviceID, destination: destination, completion: completion)
        else {
            return
        }
        imageCaptureTransfers.createFolderHandle(named: name, in: destination, on: camera) { result in
            completion(result.map { _ in () })
        }
    }

    func copy(item source: MTPFileNode,
              into destination: MTPFileNode,
              on deviceID: String,
              cancellation: FileTransferCancellation? = nil,
              completion: @escaping (Result<Void, Error>) -> Void) {
        if usbDevices[deviceID] != nil {
            usbBackend.perform(on: deviceID, cancellation: cancellation, {
                try $0.moveOrCopy(source, into: destination, copying: true)
            }, completion: completion)
            return
        }
        guard
            let camera = writableCamera(for: deviceID, destination: destination, completion: completion)
        else {
            return
        }
        guard source.handle != 0, !source.isStorageRoot else {
            completion(.failure(MTPServiceError.invalidDeviceResponse))
            return
        }
        imageCaptureTransport.sendCommand(operationCode: MTPOperation.copyObject,
                                          parameters: [source.handle, destination.storageID, moveOrCopyParentHandle(for: destination)],
                                          on: camera,
                                          cancellation: cancellation) { result in
            completion(result.map { _ in () })
        }
    }

    func delete(item: MTPFileNode, on deviceID: String, completion: @escaping (Result<Void, Error>) -> Void) {
        if usbDevices[deviceID] != nil {
            usbBackend.perform(on: deviceID, {
                try $0.delete(item)
            }, completion: completion)
            return
        }
        guard let camera = camerasByID[deviceID], camera.hasOpenSession else {
            completion(.failure(MTPServiceError.deviceUnavailable))
            return
        }
        guard rawMTPDeviceIDs.contains(deviceID), item.handle != 0, !item.isStorageRoot else {
            completion(.failure(MTPServiceError.mutationUnsupported))
            return
        }
        imageCaptureTransport.sendCommand(operationCode: MTPOperation.deleteObject, parameters: [item.handle, 0], on: camera) { result in
            completion(result.map { _ in () })
        }
    }

    func importFiles(at urls: [URL],
                     into destination: MTPFileNode,
                     on deviceID: String,
                     cancellation: FileTransferCancellation,
                     progress: @escaping (FileTransferProgress) -> Void,
                     completion: @escaping (Result<Void, Error>) -> Void) {
        if usbDevices[deviceID] != nil {
            usbBackend.perform(on: deviceID, cancellation: cancellation, {
                try $0.upload(urls, into: destination, cancellation: cancellation, progress: progress)
            }, completion: completion)
            return
        }
        guard
            let camera = writableCamera(for: deviceID, destination: destination, completion: completion)
        else {
            return
        }

        imageCaptureTransfers.upload(at: urls, into: destination, on: camera, cancellation: cancellation,
                                     progress: progress, completion: completion)
    }

    func export(item: MTPFileNode,
                to destinationURL: URL,
                on deviceID: String,
                cancellation: FileTransferCancellation,
                progress: @escaping (FileTransferProgress) -> Void,
                completion: @escaping (Result<Void, Error>) -> Void) {
        let request = PendingExport(item: item,
                                    destinationURL: destinationURL,
                                    deviceID: deviceID,
                                    cancellation: cancellation,
                                    progress: progress,
                                    completion: completion)

        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.enqueueExport(request) }
            return
        }
        enqueueExport(request)
    }

    // MARK: - Transfer helpers

    private func enqueueExport(_ request: PendingExport) {
        pendingExports.append(request)
        startNextExportIfNeeded()
    }

    private func startNextExportIfNeeded() {
        guard !isExportInProgress, !pendingExports.isEmpty else { return }
        let request = pendingExports.removeFirst()
        guard !request.cancellation.isCancelled else {
            request.completion(.failure(FileTransferError.cancelled))
            startNextExportIfNeeded()
            return
        }
        if usbDevices[request.deviceID] != nil {
            isExportInProgress = true
            usbBackend.perform(on: request.deviceID, cancellation: request.cancellation, {
                try $0.download(request)
            }) { [weak self] result in
                self?.finishExportRequest(request, result: result)
            }
            return
        }
        guard let camera = camerasByID[request.deviceID],
              camera.hasOpenSession,
              rawMTPDeviceIDs.contains(request.deviceID),
              !request.item.isStorageRoot
        else {
            request.completion(.failure(MTPServiceError.deviceUnavailable))
            startNextExportIfNeeded()
            return
        }

        isExportInProgress = true
        imageCaptureTransfers.download(request, on: camera) { [weak self] result in
            self?.finishExportRequest(request, result: result)
        }
    }

    private func finishExportRequest(_ request: PendingExport, result: Result<Void, Error>) {
        isExportInProgress = false
        request.completion(result)
        startNextExportIfNeeded()
    }

    private func writableCamera(for deviceID: String,
                                destination: MTPFileNode,
                                completion: @escaping (Result<Void, Error>) -> Void) -> ICCameraDevice? {
        guard let camera = camerasByID[deviceID], camera.hasOpenSession else {
            completion(.failure(MTPServiceError.deviceUnavailable))
            return nil
        }
        guard rawMTPDeviceIDs.contains(deviceID),
            camera.capabilities.contains(ICDeviceCapability.cameraDeviceCanAcceptPTPCommands.rawValue)
        else {
            completion(.failure(MTPServiceError.mutationUnsupported))
            return nil
        }
        guard destination.isFolder, !destination.isLocked, destination.storageID != 0 else {
            completion(.failure(MTPServiceError.invalidDestination))
            return nil
        }
        return camera
    }

    private func moveOrCopyParentHandle(for destination: MTPFileNode) -> UInt32 {
        destination.isStorageRoot ? 0 : destination.handle
    }

    // MARK: - Image Capture discovery and fallback catalog

    func isAndroidMTPCandidate(_ camera: ICCameraDevice) -> Bool {
        guard camera.transportType == ICDeviceTransport.transportTypeUSB.rawValue else { return false }
        return camera.usbVendorID != 0x05ac
    }

    func performOnMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    func publishDevices() {
        let selectedUSB = activeUSBDeviceID.flatMap { usbDevices[$0] }
        if let id = selectedDeviceID, id != activeUSBDeviceID, let usb = usbDevices[id],
           camerasByID.values.contains(where: { matches($0, usb: usb) }) {
            // Image Capture can report a device while its USB fallback is opening.
            selectedDeviceID = nil
            usbStorageRequest = nil
            usbBackend.closeSession()
        }
        let cameras = camerasByID.filter { _, camera in
            selectedUSB.map { !matches(camera, usb: $0) } ?? true
        }
        let directDevices = usbDevices.values.filter { device in
            !cameras.values.contains { matches($0, usb: device) }
        }
        let devices = cameras.map { id, camera in
            MTPDevice(id: id, name: camera.name ?? "Android device", icon: SystemIcons.phone)
        } + directDevices.map {
            MTPDevice(id: $0.id, name: $0.name, icon: SystemIcons.phone)
        }
        onDevicesChanged?(devices.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
    }

    private func matches(_ camera: ICCameraDevice, usb: USBMTPDevice) -> Bool {
        UInt32(bitPattern: camera.usbLocationID) == usb.usb.location
            && camera.usbVendorID == Int32(usb.usb.vendor) && camera.usbProductID == Int32(usb.usb.product)
    }

    private func updateUSBDevices(_ devices: [String: USBMTPDevice]) {
        guard isRunning else { return }
        if let id = selectedDeviceID, usbDevices[id] != nil, devices[id] == nil {
            selectedDeviceID = nil
            usbStorageRequest = nil
            activeUSBDeviceID = nil
        }
        usbDevices = devices
        publishDevices()
    }

    private func refreshUSBStorage(on id: String) {
        let request = UUID()
        usbStorageRequest = request
        onLoadingChanged?(id, "Reading Android device's storage...")
        usbBackend.perform(on: id, { try $0.storageRoots() }) { [weak self] result in
            guard let self = self, self.selectedDeviceID == id, self.usbStorageRequest == request else { return }
            switch result {
            case .success(let roots):
                self.activeUSBDeviceID = id
                self.onContentsChanged?(id, roots)
            case .failure(let error): self.onError?(id, error.localizedDescription)
            }
        }
    }

    func publishCameraContents(for camera: ICCameraDevice) {
        let id = imageCaptureDeviceID(for: camera)
        guard selectedDeviceID == id else { return }
        let nodes = (camera.contents ?? []).map { makeNode(from: $0, deviceID: id, path: "", parentID: nil) }
            .sorted(by: MTPFileNode.displayOrder)
        rootsByDeviceID[id] = nodes
        onContentsChanged?(id, nodes)
    }

    private func makeNode(from item: ICCameraItem, deviceID: String, path: String, parentID: String?) -> MTPFileNode {
        let name = item.name ?? "Untitled"
        let itemPath = path + "/" + name
        let handle = item.ptpObjectHandle
        let id = "\(deviceID):\(handle):\(itemPath)"
        let folder = item as? ICCameraFolder
        let file = item as? ICCameraFile
        let node = MTPFileNode(id: id,
                               handle: handle,
                               storageID: 0,
                               name: name,
                               isFolder: folder != nil,
                               size: file.map { Int64($0.fileSize) },
                               modifiedAt: item.modificationDate,
                               isLocked: item.isLocked,
                               parentID: parentID)
        node.children = (folder?.contents ?? []).map { makeNode(from: $0, deviceID: deviceID, path: itemPath, parentID: id) }
            .sorted(by: MTPFileNode.displayOrder)
        return node
    }

}
