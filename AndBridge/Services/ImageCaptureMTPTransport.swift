import Foundation
import ImageCaptureCore

private struct PendingMTPCommand {
    let id = UUID()
    let operationCode: UInt16
    let command: Data
    let outData: Data?
    let camera: ICCameraDevice
    let cancellation: FileTransferCancellation?
    let completion: (Result<MTPCommandResult, Error>) -> Void
}

private struct ActiveMTPCommand {
    let request: PendingMTPCommand
    var cancellationHandlerID: UUID?
    var timeout: DispatchWorkItem?
    var completionDelivered = false

    mutating func clearHandlers() {
        timeout?.cancel()
        timeout = nil
        request.cancellation?.removeCancellationHandler(cancellationHandlerID)
        cancellationHandlerID = nil
    }
}

final class ImageCaptureMTPTransport {

    private let shouldReopenSession: (ICCameraDevice) -> Bool
    private var nextTransactionID: UInt32 = 1
    private var pendingMTPCommands: [PendingMTPCommand] = []
    private var activeMTPCommand: ActiveMTPCommand?
    private var recoveringMTPDeviceIDs = Set<String>()

    init(shouldReopenSession: @escaping (ICCameraDevice) -> Bool) {
        self.shouldReopenSession = shouldReopenSession
    }

    func sendCommand(operationCode: UInt16,
                     parameters: [UInt32],
                     on camera: ICCameraDevice,
                     cancellation: FileTransferCancellation? = nil,
                     retriesRemaining: Int = 2,
                     completion: @escaping (Result<Data, Error>) -> Void) {
        sendCommandWithResponse(operationCode: operationCode,
                                parameters: parameters,
                                outData: nil,
                                on: camera,
                                cancellation: cancellation) { [weak self] result in
            guard let self = self else { return }
            if case .failure(let error) = result,
                retriesRemaining > 0,
                cancellation?.isCancelled != true,
                Self.isDeviceBusyError(error) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    self.sendCommand(operationCode: operationCode,
                                     parameters: parameters,
                                     on: camera,
                                     cancellation: cancellation,
                                     retriesRemaining: retriesRemaining - 1,
                                     completion: completion)
                }
                return
            }
            completion(result.map(\.data))
        }
    }

    func sendCommandWithResponse(operationCode: UInt16,
                                 parameters: [UInt32],
                                 outData: Data?,
                                 on camera: ICCameraDevice,
                                 cancellation: FileTransferCancellation? = nil,
                                 completion: @escaping (Result<MTPCommandResult, Error>) -> Void) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.sendCommandWithResponse(operationCode: operationCode,
                                              parameters: parameters,
                                              outData: outData,
                                              on: camera,
                                              cancellation: cancellation,
                                              completion: completion)
            }
            return
        }

        guard cancellation?.isCancelled != true else {
            completion(.failure(FileTransferError.cancelled))
            return
        }

        let transactionID = nextTransactionID
        nextTransactionID &+= 1
        let command = MTPCodec.command(operationCode: operationCode, transactionID: transactionID, parameters: parameters)
        pendingMTPCommands.append(PendingMTPCommand(operationCode: operationCode,
                                                    command: command,
                                                    outData: outData,
                                                    camera: camera,
                                                    cancellation: cancellation,
                                                    completion: completion))
        startNextMTPCommandIfNeeded()
    }

    private func startNextMTPCommandIfNeeded() {
        while activeMTPCommand == nil, recoveringMTPDeviceIDs.isEmpty, !pendingMTPCommands.isEmpty {
            let request = pendingMTPCommands.removeFirst()
            if request.cancellation?.isCancelled == true {
                request.completion(.failure(FileTransferError.cancelled))
            } else if !request.camera.hasOpenSession {
                request.completion(.failure(MTPServiceError.deviceUnavailable))
            } else {
                startMTPCommand(request)
            }
        }
    }

    private func startMTPCommand(_ request: PendingMTPCommand) {
        let cancellationHandlerID = request.cancellation?.registerCancellationHandler { [weak self] in
            DispatchQueue.main.async {
                self?.interruptActiveMTPCommand(withID: request.id, error: FileTransferError.cancelled)
            }
        }
        let timeout = DispatchWorkItem { [weak self] in
            self?.interruptActiveMTPCommand(withID: request.id, error: MTPServiceError.commandTimedOut)
        }
        activeMTPCommand = ActiveMTPCommand(request: request, cancellationHandlerID: cancellationHandlerID, timeout: timeout)
        DispatchQueue.main.asyncAfter(deadline: .now() + commandTimeout(for: request), execute: timeout)

        request.camera.requestSendPTPCommand(request.command, outData: request.outData) { [weak self] firstData, secondData, error in
            DispatchQueue.main.async {
                self?.finishActiveMTPCommand(request, firstData: firstData, secondData: secondData, error: error)
            }
        }
    }

    private func commandTimeout(for request: PendingMTPCommand) -> TimeInterval {
        let outgoingMiB = Double(request.outData?.count ?? 0) / (1024 * 1024)
        return min(300, 60 + outgoingMiB * 2)
    }

    private func interruptActiveMTPCommand(withID id: UUID, error: Error) {
        guard let active = activeMTPCommand,
            active.request.id == id,
            !active.completionDelivered
        else { return }
        deliverActiveMTPCommandCompletion(.failure(error))
        recoverMTPTransport(after: active.request)
    }

    private func finishActiveMTPCommand(_ request: PendingMTPCommand,
                                        firstData: Data,
                                        secondData: Data,
                                        error: Error?) {
        guard let active = activeMTPCommand, active.request.id == request.id else { return }
        if !active.completionDelivered {
            deliverActiveMTPCommandCompletion(
                commandResult(for: request,
                              firstData: firstData,
                              secondData: secondData,
                              error: error)
            )
        }
        clearActiveMTPCommand()
        startNextMTPCommandIfNeeded()
    }

    private func deliverActiveMTPCommandCompletion(_ result: Result<MTPCommandResult, Error>) {
        guard var active = activeMTPCommand, !active.completionDelivered else { return }
        active.completionDelivered = true
        active.clearHandlers()
        activeMTPCommand = active
        active.request.completion(result)
    }

    private func clearActiveMTPCommand() {
        activeMTPCommand?.clearHandlers()
        activeMTPCommand = nil
    }

    private func recoverMTPTransport(after request: PendingMTPCommand) {
        let deviceID = imageCaptureDeviceID(for: request.camera)
        guard recoveringMTPDeviceIDs.insert(deviceID).inserted else { return }
        if request.camera.hasOpenSession {
            request.camera.requestCloseSession()
        } else {
            mtpDeviceSessionDidClose(request.camera)
        }
    }

    func mtpDeviceSessionDidClose(_ camera: ICCameraDevice) {
        let id = imageCaptureDeviceID(for: camera)
        finishCommandForClosedCamera(camera)

        guard recoveringMTPDeviceIDs.contains(id) else {
            startNextMTPCommandIfNeeded()
            return
        }
        guard shouldReopenSession(camera) else {
            recoveringMTPDeviceIDs.remove(id)
            startNextMTPCommandIfNeeded()
            return
        }
        camera.requestOpenSession()
    }

    func mtpDeviceSessionDidOpen(_ camera: ICCameraDevice, error: Error?) {
        let id = imageCaptureDeviceID(for: camera)
        guard recoveringMTPDeviceIDs.remove(id) != nil else { return }
        if error != nil { failPendingCommands(for: camera) }
        startNextMTPCommandIfNeeded()
    }

    func mtpDeviceWasRemoved(_ camera: ICCameraDevice) {
        let id = imageCaptureDeviceID(for: camera)
        recoveringMTPDeviceIDs.remove(id)
        finishCommandForClosedCamera(camera)
        failPendingCommands(for: camera)
        startNextMTPCommandIfNeeded()
    }

    private func finishCommandForClosedCamera(_ camera: ICCameraDevice) {
        guard activeMTPCommand?.request.camera === camera else { return }
        deliverActiveMTPCommandCompletion(.failure(MTPServiceError.deviceUnavailable))
        clearActiveMTPCommand()
    }

    private func failPendingCommands(for camera: ICCameraDevice) {
        let removedRequests = pendingMTPCommands.filter { $0.camera === camera }
        pendingMTPCommands.removeAll { $0.camera === camera }
        for request in removedRequests {
            request.completion(.failure(MTPServiceError.deviceUnavailable))
        }
    }

    func requestObjectSize(handle: UInt32,
                           on camera: ICCameraDevice,
                           cancellation: FileTransferCancellation? = nil,
                           completion: @escaping (Result<UInt64, Error>) -> Void) {
        sendCommand(operationCode: MTPOperation.getObjectPropValue,
                    parameters: [handle, MTPObjectProperty.objectSize],
                    on: camera,
                    cancellation: cancellation) { result in
            completion(result.flatMap { data in Result { try MTPCodec.objectSize(from: data) } })
        }
    }

    static func isDeviceBusyError(_ error: Error) -> Bool {
        guard case MTPServiceError.response(_, let code) = error else { return false }
        return code == 0x2019
    }

    private func commandResult(for request: PendingMTPCommand,
                               firstData: Data,
                               secondData: Data,
                               error: Error?) -> Result<MTPCommandResult, Error> {
        if let error = error { return .failure(error) }

        let response: Data
        let inputData: Data
        if MTPCodec.containerType(of: secondData) == 3 {
            response = secondData
            inputData = firstData
        } else if MTPCodec.containerType(of: firstData) == 3 {
            response = firstData
            inputData = secondData
        } else {
            return .failure(MTPServiceError.invalidDeviceResponse)
        }

        guard let responseCode = MTPCodec.responseCode(from: response) else { return .failure(MTPServiceError.invalidDeviceResponse) }
        guard responseCode == 0x2001 else { return .failure(MTPServiceError.response(request.operationCode, responseCode)) }

        do {
            return .success(MTPCommandResult(data: try MTPCodec.validatedPayload(from: inputData,
                                                                                 operationCode: request.operationCode),
                                             parameters: MTPCodec.responseParameters(from: response)))
        } catch {
            return .failure(MTPServiceError.invalidDeviceResponse)
        }
    }

}

func imageCaptureDeviceID(for device: ICDevice) -> String {
    if let uuid = device.uuidString, !uuid.isEmpty { return uuid }
    return "usb-\(device.usbVendorID)-\(device.usbProductID)-\(device.usbLocationID)"
}

