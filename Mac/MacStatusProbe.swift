import Foundation
import IOKit.ps
import CoreWLAN
import Network

/// What this Mac reports about itself on the paired LAN status reply.
enum MacStatusProbe {
    static func current(interface: NWInterface.InterfaceType?) -> MacStatusReport {
        MacStatusReport(battery: battery(), link: link(interface))
    }

    /// The internal battery, if this Mac has one.
    static func battery() -> MacBattery? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let current = description[kIOPSCurrentCapacityKey] as? Int,
                  let capacity = description[kIOPSMaxCapacityKey] as? Int, capacity > 0 else { continue }
            return MacBattery(percent: min(100, max(0, current * 100 / capacity)),
                              charging: description[kIOPSIsChargingKey] as? Bool ?? false)
        }
        return nil
    }

    /// The link the phone's request arrived on. Wi-Fi adds its generation
    /// from the PHY mode, 6E on the 6 GHz band. The network name is never read.
    static func link(_ interface: NWInterface.InterfaceType?) -> NetworkLink? {
        switch interface {
        case .wiredEthernet: return .ethernet
        case .wifi: return .wifi(generation: wifiGeneration())
        default: return nil
        }
    }

    private static func wifiGeneration() -> String? {
        guard let wifi = CWWiFiClient.shared().interface() else { return nil }
        switch wifi.activePHYMode() {
        case .mode11be: return "7"
        case .mode11ax: return wifi.wlanChannel()?.channelBand == .band6GHz ? "6E" : "6"
        case .mode11ac: return "5"
        case .mode11n: return "4"
        default: return nil
        }
    }
}
