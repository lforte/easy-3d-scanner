import CoreWLAN

/// Faixa do Wi‑Fi em que o Mac está. O sistema não deixa um app escolher a faixa; dá só para ler e avisar.
nonisolated enum WiFiStatus {
    /// 2.4, 5 ou 6 (GHz); `nil` sem Wi‑Fi ligado ou associado.
    static func bandGHz() -> Double? {
        switch CWWiFiClient.shared().interface()?.wlanChannel()?.channelBand {
        case .band2GHz: return 2.4
        case .band5GHz: return 5
        case .band6GHz: return 6
        default: return nil
        }
    }
}
