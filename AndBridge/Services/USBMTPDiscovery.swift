import Foundation
import IOKit

struct USBMTPDevice {
    let usb: USBDevice
    let raw: LIBMTP_raw_device_t

    var id: String { "mtp-usb-\(usb.registryID)" }
    var name: String {
        usb.name ?? raw.device_entry.product.flatMap { String(validatingUTF8: $0) } ?? "Android device"
    }
}

struct USBDevice: Equatable {
    let registryID: UInt64
    let location: UInt32
    let address: UInt8
    let vendor: UInt16
    let product: UInt16
    let name: String?
    let hasMTPInterface: Bool

    var bus: UInt32 { location >> 24 }   // libusb's Darwin bus numbering

    static func connected() -> [Self]? {
        var devices: io_iterator_t = 0
        let port: mach_port_t
        if #available(macOS 12, *) {
            port = kIOMainPortDefault
        } else {
            port = kIOMasterPortDefault
        }
        guard IOServiceGetMatchingServices(port, IOServiceMatching("IOUSBHostDevice"), &devices)
                == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(devices) }

        var result: [Self] = []
        while case let device = IOIteratorNext(devices), device != IO_OBJECT_NULL {
            defer { IOObjectRelease(device) }
            var registryID: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(device, &registryID) == KERN_SUCCESS,
                  let vendor = property(device, "idVendor") as? UInt16, vendor != 0x05ac,
                  let product = property(device, "idProduct") as? UInt16,
                  let location = property(device, "locationID") as? UInt32,
                  let address = property(device, "USB Address") as? UInt8 else { continue }

            var interfaces: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(device, kIOServicePlane, &interfaces) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(interfaces) }
            var hasMTPInterface = false
            var mayHaveMTPInterface = false
            while case let interface = IOIteratorNext(interfaces), interface != IO_OBJECT_NULL {
                defer { IOObjectRelease(interface) }
                guard IOObjectConformsTo(interface, "IOUSBHostInterface") != 0,
                      property(interface, "bNumEndpoints") as? Int == 3 else { continue }
                let interfaceClass = property(interface, "bInterfaceClass") as? Int
                let subclass = property(interface, "bInterfaceSubClass") as? Int
                let proto = property(interface, "bInterfaceProtocol") as? Int
                var entryName = [CChar](repeating: 0, count: 128)
                let name = property(interface, "USB Interface Name") as? String
                    ?? (IORegistryEntryGetName(interface, &entryName) == KERN_SUCCESS
                        ? String(validatingUTF8: entryName) : nil)
                if name?.localizedCaseInsensitiveContains("MTP") == true
                    || (interfaceClass == 6 && subclass == 1 && proto == 1 && name?.uppercased() != "PTP") {
                    hasMTPInterface = true
                }
                if interfaceClass == 0xff || interfaceClass == 6 {
                    mayHaveMTPInterface = true
                }
            }
            // libusb can inspect or activate configurations that the kernel has not configured.
            let unconfigured = (property(device, "kUSBCurrentConfiguration") as? Int ?? 0) == 0
                && property(device, "bDeviceClass") as? Int != 9
            if hasMTPInterface || mayHaveMTPInterface || unconfigured {
                result.append(Self(registryID: registryID, location: location, address: address,
                                   vendor: vendor, product: product,
                                   name: property(device, "USB Product Name") as? String,
                                   hasMTPInterface: hasMTPInterface))
            }
        }
        return result.sorted { $0.registryID < $1.registryID }
    }

    private static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}

func discoverUSBMTPDevices(_ connected: [USBDevice]) -> [String: USBMTPDevice] {
    guard !connected.isEmpty else { return [:] }
    var detected: UnsafeMutablePointer<LIBMTP_raw_device_t>?
    var detectedCount: Int32 = 0
    LIBMTP_Detect_Raw_Devices(&detected, &detectedCount)
    defer { LIBMTP_FreeMemory(detected) }
    let rawDevices = UnsafeBufferPointer(start: detected, count: max(0, Int(detectedCount)))

    var result: [String: USBMTPDevice] = [:]
    for usb in connected {
        let raw = rawDevices.first {
            $0.bus_location == usb.bus && $0.devnum == usb.address
                && $0.device_entry.vendor_id == usb.vendor && $0.device_entry.product_id == usb.product
        }
        // libmtp probes for the MTP interface string and Microsoft compatibility descriptors.
        // Also accept an explicitly advertised MTP interface before the device can be opened.
        guard raw != nil || usb.hasMTPInterface else { continue }
        let entry = LIBMTP_device_entry_t(vendor: nil, vendor_id: usb.vendor,
                                         product: nil, product_id: usb.product, device_flags: 0)
        let fallback = LIBMTP_raw_device_t(device_entry: entry, bus_location: usb.bus, devnum: usb.address)
        let device = USBMTPDevice(usb: usb, raw: raw ?? fallback)
        result[device.id] = device
    }
    return result
}
