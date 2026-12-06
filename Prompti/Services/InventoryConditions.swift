import Foundation
import Network
import Observation
#if os(iOS)
import UIKit
#elseif os(macOS)
import IOKit.ps
#endif

@MainActor
@Observable
final class InventoryConditions {
    private(set) var hasNetwork = false
    private(set) var usesWiFi = false
    private(set) var isConstrained = false
    private let monitor = NWPathMonitor()

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                self?.hasNetwork = path.status == .satisfied
                self?.usesWiFi = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
                self?.isConstrained = path.isConstrained
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.prompti.inventory-network"))
        #if os(iOS)
        UIDevice.current.isBatteryMonitoringEnabled = true
        #endif
    }

    deinit { monitor.cancel() }

    func allowsPreparation(wifiOnly: Bool, onDevice: Bool) -> Bool {
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled else { return false }
        #if os(iOS)
        let battery = UIDevice.current.batteryLevel
        guard battery < 0 || battery > 0.2 || UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full else { return false }
        #elseif os(macOS)
        guard Self.macHasSufficientPower() else { return false }
        #endif
        return onDevice || (hasNetwork && !isConstrained && (!wifiOnly || usesWiFi))
    }

    #if os(macOS)
    private static func macHasSufficientPower() -> Bool {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef],
              !list.isEmpty else {
            // Desktop Macs (Mac Studio / Mac mini / iMac) have no battery and are always AC powered.
            return true
        }
        for source in list {
            guard let desc = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue() as? [String: Any] else { continue }
            if let state = desc[kIOPSPowerSourceStateKey] as? String, state == kIOPSACPowerValue {
                return true
            }
            if let capacity = desc[kIOPSCurrentCapacityKey] as? Int, capacity > 20 {
                return true
            }
        }
        return false
    }
    #endif
}
