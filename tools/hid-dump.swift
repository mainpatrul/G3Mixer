// G3 HID dump: lists the HID interface(s) and prints every raw input report.
// usage: hid-dump            -> listen forever
//        hid-dump --send XX.. -> also send an output report (hex, first byte = report id)

import Foundation
import IOKit.hid

let vendorID = 0x352f
let productID = 0x0010
let reportBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)

func hexstr(_ p: UnsafePointer<UInt8>, _ n: Int) -> String {
    return (0..<n).map { String(format: "%02x", p[$0]) }.joined(separator: " ")
}

func stamp() -> String {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss.SSS"
    return f.string(from: Date())
}

func dumpDevice(_ device: IOHIDDevice) {
    func prop(_ key: String) -> String {
        if let v = IOHIDDeviceGetProperty(device, key as CFString) {
            return "\(v)"
        }
        return "-"
    }
    print("=== device ===")
    print("product:   \(prop(kIOHIDProductKey))")
    print("manufacturer: \(prop(kIOHIDManufacturerKey))")
    print("serial:    \(prop(kIOHIDSerialNumberKey))")
    print("vendorID:  \(prop(kIOHIDVendorIDKey))  productID: \(prop(kIOHIDProductIDKey))")
    print("usagePage: \(prop(kIOHIDPrimaryUsagePageKey))  usage: \(prop(kIOHIDPrimaryUsageKey))")
    print("maxInputReportSize: \(prop(kIOHIDMaxInputReportSizeKey))  maxOutput: \(prop(kIOHIDMaxOutputReportSizeKey))  maxFeature: \(prop(kIOHIDMaxFeatureReportSizeKey))")

    if let desc = IOHIDDeviceGetProperty(device, kIOHIDReportDescriptorKey as CFString) as? Data {
        print("report descriptor (\(desc.count) bytes):")
        print("  " + desc.map { String(format: "%02x", $0) }.joined(separator: " "))
    }

    if let elems = IOHIDDeviceCopyMatchingElements(device, nil, 0) as? [IOHIDElement] {
        print("elements (\(elems.count)):")
        for e in elems {
            let t = IOHIDElementGetType(e).rawValue
            let up = IOHIDElementGetUsagePage(e)
            let u = IOHIDElementGetUsage(e)
            let rid = IOHIDElementGetReportID(e)
            let mn = IOHIDElementGetLogicalMin(e)
            let mx = IOHIDElementGetLogicalMax(e)
            print(String(format: "  type=%d page=0x%04x usage=0x%04x reportID=%d range=%d..%d", t, up, u, rid, mn, mx))
        }
    }
    print("==============")
    fflush(stdout)

    IOHIDDeviceRegisterInputReportCallback(device, reportBuffer, 4096, { _, _, _, _, reportID, report, len in
        print("\(stamp()) IN  id=\(reportID) len=\(len) [\(hexstr(report, len))]")
        fflush(stdout)
    }, nil)

    let r = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
    if r != kIOReturnSuccess {
        print("!! IOHIDDeviceOpen failed: 0x\(String(r, radix: 16))  (grant Input Monitoring to your terminal?)")
    }
}

let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
let matching: [String: Any] = [
    kIOHIDVendorIDKey as String: vendorID,
    kIOHIDProductIDKey as String: productID,
]
IOHIDManagerSetDeviceMatching(manager, matching as CFDictionary)

IOHIDManagerRegisterDeviceMatchingCallback(manager, { _, _, _, device in
    dumpDevice(device)
}, nil)

IOHIDManagerRegisterDeviceRemovalCallback(manager, { _, _, _, _ in
    print("\(stamp()) device removed")
    fflush(stdout)
}, nil)

IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
let openResult = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
print("manager open: 0x\(String(openResult, radix: 16))")
fflush(stdout)

// optional: send an output report to the device, e.g. hid-dump --send 00 ff 01
if let idx = CommandLine.arguments.firstIndex(of: "--send"), idx + 1 < CommandLine.arguments.count {
    let bytes = CommandLine.arguments[idx + 1].split(separator: " ").compactMap { UInt8($0, radix: 16) }
    if let devs = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>, let dev = devs.first {
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: bytes.count)
        buf.initialize(from: bytes, count: bytes.count)
        let res = IOHIDDeviceSetReport(dev, kIOHIDReportTypeOutput, CFIndex(bytes[0]), buf, bytes.count)
        print("sent output report, result 0x\(String(res, radix: 16))")
    }
}

RunLoop.current.run()
