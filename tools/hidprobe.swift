// Minimal HID probe: enumerate Drunkdeer interfaces, open each, send an LED
// command, and report the IOReturn + any echo. Go-back-to-basics test.
import Foundation
import IOKit.hid

let vendorKey = kIOHIDVendorIDKey as String
// Match vendor + usage page 0xFF00 exactly like the Rust daemon
let match = [vendorKey: 13613, kIOHIDDeviceUsagePageKey: 0xFF00] as CFDictionary
let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
IOHIDManagerSetDeviceMatching(mgr, match)
IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
guard IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else {
    print("manager open FAILED"); exit(1)
}
// give the runloop a moment to populate devices
RunLoop.current.run(until: Date().addingTimeInterval(0.5))
guard let devices = IOHIDManagerCopyDevices(mgr) as? Set<IOHIDDevice> else {
    print("no devices"); exit(1)
}
print("found \(devices.count) interfaces")

var idx = 0
let sorted = devices.sorted { a, b in
    let pa = (IOHIDDeviceGetProperty(a, kIOHIDPrimaryUsagePageKey as CFString) as? Int) ?? 0
    let pb = (IOHIDDeviceGetProperty(b, kIOHIDPrimaryUsagePageKey as CFString) as? Int) ?? 0
    return pa < pb
}
for dev in sorted {
    idx += 1
    let page = (IOHIDDeviceGetProperty(dev, kIOHIDDeviceUsagePageKey as CFString) as? Int)
            ?? (IOHIDDeviceGetProperty(dev, kIOHIDPrimaryUsagePageKey as CFString) as? Int) ?? -1
    let pid    = (IOHIDDeviceGetProperty(dev, kIOHIDProductIDKey as CFString) as? Int) ?? -1
    let outSize = (IOHIDDeviceGetProperty(dev, kIOHIDMaxOutputReportSizeKey as CFString) as? Int) ?? -1
    let featSize = (IOHIDDeviceGetProperty(dev, kIOHIDMaxFeatureReportSizeKey as CFString) as? Int) ?? -1
    print("=== interface \(idx): usagePage=0x\(String(page, radix: 16)) productID=\(pid) maxOut=\(outSize) maxFeat=\(featSize)")

    let openR = IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone))
    print("  open: 0x\(String(UInt32(bitPattern: openR), radix: 16))")
    if openR != kIOReturnSuccess { continue }

    // Try sending LED mode 8 (Always Light, white, bright) as OUTPUT report id 4
    var pkt = [UInt8](repeating: 0, count: 64)
    pkt[0] = 0x04; pkt[1] = 0xAE; pkt[2] = 0x01; pkt[3] = 0x00; pkt[4] = 0x00
    pkt[5] = 0x08; pkt[6] = 7; pkt[7] = 9; pkt[8] = 7
    let rOut = pkt.withUnsafeBytes { b in
        IOHIDDeviceSetReport(dev, kIOHIDReportTypeOutput, 4, b.bindMemory(to: UInt8.self).baseAddress!, 64)
    }
    print("  SetReport OUTPUT id4: 0x\(String(UInt32(bitPattern: rOut), radix: 16))")

    // Also try FEATURE report (some vendors use feature for config)
    let rFeat = pkt.withUnsafeBytes { b in
        IOHIDDeviceSetReport(dev, kIOHIDReportTypeFeature, 4, b.bindMemory(to: UInt8.self).baseAddress!, 64)
    }
    print("  SetReport FEATURE id4: 0x\(String(UInt32(bitPattern: rFeat), radix: 16))")


    if idx == 1 {
        // Dump element tree
        if let elements = IOHIDDeviceCopyMatchingElements(dev, nil, IOOptionBits(kIOHIDOptionsTypeNone)) as? [IOHIDElement] {
            print("  elements: \(elements.count)")
            for el in elements {
                let ep = IOHIDElementGetUsagePage(el)
                let eu = IOHIDElementGetUsage(el)
                let ty = IOHIDElementGetType(el)
                let reportID = IOHIDElementGetReportID(el)
                let cookie = IOHIDElementGetCookie(el)
                if ep == 0xFF00 || ep >= 0xFF00 || reportID == 4 {
                    print("    el page=0x\(String(ep, radix: 16)) usage=0x\(String(eu, radix: 16)) type=\(ty.rawValue) reportID=\(reportID) cookie=0x\(String(cookie, radix: 16))")
                }
            }
            // Try setting a value on the first vendor-page element via IOHIDValue
            if let vendor = elements.first(where: { IOHIDElementGetUsagePage($0) >= 0xFF00 }) {
                let v = IOHIDValueCreateWithIntegerValue(kCFAllocatorDefault, vendor, 0, 4)
                let r = IOHIDDeviceSetValue(dev, vendor, v)
                print("  IOHIDDeviceSetValue vendor elem: 0x\(String(UInt32(bitPattern: r), radix: 16))")
            }
        }
        // Try SetReport with report id 0 (unnumbered)
        var pkt0 = [UInt8](repeating: 0, count: 64)
        pkt0[0] = 0x04; pkt0[1] = 0xAE; pkt0[2] = 0x01
        pkt0[5] = 0x08; pkt0[6] = 7; pkt0[7] = 9; pkt0[8] = 7
        let r0 = pkt0.withUnsafeBytes { b in
            IOHIDDeviceSetReport(dev, kIOHIDReportTypeOutput, 0, b.bindMemory(to: UInt8.self).baseAddress!, 64)
        }
        print("  SetReport OUTPUT id0: 0x\(String(UInt32(bitPattern: r0), radix: 16))")
        usleep(500_000)

        // Visible test: cycle 4 distinct modes, 3s each, via OUTPUT id4
        for m: UInt8 in [8, 1, 4, 19] {
            var p2 = [UInt8](repeating: 0, count: 64)
            p2[0] = 0x04; p2[1] = 0xAE; p2[2] = 0x01
            p2[5] = m; p2[6] = 7; p2[7] = 9; p2[8] = (m == 8 ? 7 : 0)
            let rr = p2.withUnsafeBytes { b in
                IOHIDDeviceSetReport(dev, kIOHIDReportTypeOutput, 4, b.bindMemory(to: UInt8.self).baseAddress!, 64)
            }
            print("  VISIBLE mode=\(m) rc=0x\(String(UInt32(bitPattern: rr), radix: 16))")
            usleep(3_000_000)
        }
    }
    usleep(300_000)
    IOHIDDeviceClose(dev, IOOptionBits(kIOHIDOptionsTypeNone))
}
print("done")
