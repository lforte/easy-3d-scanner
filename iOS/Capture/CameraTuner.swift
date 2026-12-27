@preconcurrency import AVFoundation
import SwiftUI

/// Ajustes da câmera durante a captura: cada parâmetro fica no automático ou é fixado à mão.
///
/// Serve tanto para a câmera comum (`AVCaptureSession`) quanto para a do ARKit, que também entrega o
/// `AVCaptureDevice` em uso. Fixar foco, exposição e cor deixa as fotos iguais entre si, o que ajuda a
/// fotogrametria.
@Observable
final class CameraTuner {
    enum Parameter: CaseIterable { case focus, iso, shutter, aperture, whiteBalance }

    /// Parâmetros no automático.
    private(set) var automatic = Set(Parameter.allCases)
    /// Valores em uso: os escolhidos à mão ou, no automático, os que a câmera está usando agora.
    private(set) var lensPosition: Float = 0.5
    private(set) var iso: Float = 100
    private(set) var shutter: Double = 1.0 / 60
    private(set) var aperture: Float = 0
    private(set) var temperature: Float = 5000
    /// Compensação de exposição (EV), só com a exposição toda automática.
    var bias: Float = 0 { didSet { applyExposure() } }

    /// Limita o tempo de exposição para o movimento da mão ou do prato não borrar a foto.
    var limitsMotionBlur: Bool { didSet { UserDefaults.standard.set(!limitsMotionBlur, forKey: "allowsSlowShutter"); applyExposure() } }
    /// Descarta (e refaz) fotos sem nitidez.
    var rejectsBlurry: Bool { didSet { UserDefaults.standard.set(!rejectsBlurry, forKey: "keepsBlurryPhotos") } }
    /// Fotos por empilhamento de foco; 1 = desligado.
    var stackCount = 1

    private(set) var isReady = false
    /// Avisa quando algo sai do automático (a câmera dupla com profundidade não aceita ajuste manual).
    @ObservationIgnored var onManualChange: (() -> Void)?

    @ObservationIgnored private(set) var device: AVCaptureDevice?
    @ObservationIgnored private var loop: Task<Void, Never>?
    /// Durante o empilhamento o foco é do app: a leitura automática não mexe nele.
    @ObservationIgnored private var focusReserved = false

    static let slowestShutter = 1.0 / 120

    init() {
        limitsMotionBlur = !UserDefaults.standard.bool(forKey: "allowsSlowShutter")
        rejectsBlurry = !UserDefaults.standard.bool(forKey: "keepsBlurryPhotos")
    }

    // MARK: Aparelho

    func attach(_ device: AVCaptureDevice?) {
        self.device = device
        isReady = device != nil
        guard let device else { return }
        aperture = device.lensAperture
        for p in Parameter.allCases where !supports(p) { automatic.insert(p) }
        applyFocus()
        applyExposure()
        applyWhiteBalance()
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                self?.tick()
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    func detach() {
        loop?.cancel()
        loop = nil
        device = nil
        isReady = false
    }

    func supports(_ p: Parameter) -> Bool {
        guard let device else { return false }
        switch p {
        case .focus: return device.isLockingFocusWithCustomLensPositionSupported
        case .iso, .shutter: return device.isExposureModeSupported(.custom)
        case .aperture: return apertureRange != nil
        case .whiteBalance: return device.isLockingWhiteBalanceWithCustomDeviceGainsSupported
        }
    }

    /// Só existe nos iPhones com abertura variável (iPhone 18 Pro em diante); nos outros a lente é fixa.
    var apertureRange: ClosedRange<Float>? {
        guard #available(iOS 27, *), let format = device?.activeFormat, format.maxLensAperture > format.minLensAperture + 0.05 else { return nil }
        return format.minLensAperture...format.maxLensAperture
    }

    var isoRange: ClosedRange<Float> {
        guard let f = device?.activeFormat, f.maxISO > f.minISO else { return 50...1600 }
        return f.minISO...f.maxISO
    }

    var shutterRange: ClosedRange<Double> {
        guard let f = device?.activeFormat else { return 1.0 / 1000 ... 1.0 / 30 }
        let shortest = max(f.minExposureDuration.seconds, 1.0 / 4000)
        return shortest...max(shortest * 2, min(f.maxExposureDuration.seconds, 1.0 / 15))
    }

    /// Distância mínima em que a lente consegue focar (m).
    var minimumFocusDistance: Float? {
        guard let mm = device?.minimumFocusDistance, mm > 0 else { return nil }
        return Float(mm) / 1000
    }

    // MARK: Escolhas do usuário

    func isAutomatic(_ p: Parameter) -> Bool { automatic.contains(p) }
    var isFullyAutomatic: Bool { automatic.count == Parameter.allCases.count }

    func setAutomatic(_ p: Parameter, _ on: Bool) {
        if on { automatic.insert(p) } else { automatic.remove(p) }
        if !on { onManualChange?() }
        apply(p)
    }

    func setLens(_ v: Float) { lensPosition = min(max(v, 0), 1); makeManual(.focus) }
    func setISO(_ v: Float) { iso = v; makeManual(.iso) }
    func setShutter(_ v: Double) { shutter = v; makeManual(.shutter) }
    func setAperture(_ v: Float) { aperture = v; makeManual(.aperture) }
    func setTemperature(_ v: Float) { temperature = v; makeManual(.whiteBalance) }

    private func makeManual(_ p: Parameter) {
        if automatic.contains(p) { setAutomatic(p, false) } else { apply(p) }
    }

    private func apply(_ p: Parameter) {
        switch p {
        case .focus: applyFocus()
        case .iso, .shutter, .aperture: applyExposure()
        case .whiteBalance: applyWhiteBalance()
        }
    }

    func resetToAutomatic() {
        automatic = Set(Parameter.allCases)
        bias = 0
        applyFocus()
        applyWhiteBalance()
    }

    /// Fixa tudo nos valores que a câmera está usando agora: todas as fotos saem com a mesma luz, cor e foco.
    func lockCurrentValues() {
        tick()
        for p in [Parameter.focus, .iso, .shutter, .whiteBalance] where supports(p) { automatic.remove(p) }
        onManualChange?()
        applyFocus()
        applyExposure()
        applyWhiteBalance()
    }

    /// Foca e mede a luz num ponto (0 a 1, coordenadas do sensor).
    func focus(at point: CGPoint) {
        guard isAutomatic(.focus) else { return }
        configure { device in
            if device.isFocusPointOfInterestSupported { device.focusPointOfInterest = point }
            if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
            if self.automatic.isSuperset(of: [.iso, .shutter, .aperture]), device.isExposurePointOfInterestSupported {
                device.exposurePointOfInterest = point
                if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
            }
        }
    }

    // MARK: Empilhamento de foco

    /// Posições de foco em volta da atual, da mais próxima à mais distante.
    func stackPositions() -> [Float] {
        guard stackCount > 1, supports(.focus), let device else { return [] }
        let center = isAutomatic(.focus) ? device.lensPosition : lensPosition
        let step: Float = 0.06, half = Float(stackCount - 1) / 2
        // Perto do fim do curso da lente a janela inteira anda, para não repetir a mesma posição
        let start = min(max(center - step * half, 0), 1 - step * Float(stackCount - 1))
        return (0..<stackCount).map { start + Float($0) * step }
    }

    /// Leva a lente até a posição e espera ela chegar.
    func moveLens(to position: Float) async {
        guard let device, (try? device.lockForConfiguration()) != nil else { return }
        focusReserved = true
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            device.setFocusModeLocked(lensPosition: min(max(position, 0), 1)) { _ in done.resume() }
            device.unlockForConfiguration()
        }
        try? await Task.sleep(for: .milliseconds(60)) // a lente ainda treme um instante depois de chegar
    }

    func endStack() {
        focusReserved = false
        applyFocus()
    }

    // MARK: Aplicação

    private func configure(_ body: (AVCaptureDevice) -> Void) {
        guard let device, (try? device.lockForConfiguration()) != nil else { return }
        body(device)
        device.unlockForConfiguration()
    }

    private func applyFocus() {
        guard !focusReserved else { return }
        configure { device in
            if !isAutomatic(.focus), device.isLockingFocusWithCustomLensPositionSupported {
                device.setFocusModeLocked(lensPosition: lensPosition)
            } else if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
        }
    }

    private var exposureLimit: Double { limitsMotionBlur ? min(Self.slowestShutter, shutterRange.upperBound) : shutterRange.upperBound }

    private func applyExposure() {
        configure { device in
            let limit = CMTime(seconds: Self.slowestShutter, preferredTimescale: 1_000_000)
            // `.invalid` devolve o limite padrão do formato
            device.activeMaxExposureDuration = limitsMotionBlur && limit > device.activeFormat.minExposureDuration ? limit : .invalid
            if automatic.isSuperset(of: [.iso, .shutter, .aperture]) {
                if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
                device.setExposureTargetBias(min(max(bias, device.minExposureTargetBias), device.maxExposureTargetBias))
            } else if device.isExposureModeSupported(.custom) {
                setCustomExposure(device)
            }
        }
    }

    private func setCustomExposure(_ device: AVCaptureDevice) {
        iso = min(max(iso, isoRange.lowerBound), isoRange.upperBound)
        shutter = min(max(shutter, shutterRange.lowerBound), shutterRange.upperBound)
        let duration = CMTime(seconds: shutter, preferredTimescale: 1_000_000)
        if #available(iOS 27, *), let range = apertureRange, !isAutomatic(.aperture) {
            let value = min(max(aperture, range.lowerBound), range.upperBound)
            if device.activeFormat.supportsExposureModeCustom(lensAperture: value, duration: duration, iso: iso) {
                device.setExposureModeCustom(lensAperture: value, duration: duration, iso: iso, completionHandler: nil)
                return
            }
        }
        device.setExposureModeCustom(duration: duration, iso: iso)
    }

    private func applyWhiteBalance() {
        configure { device in
            if !isAutomatic(.whiteBalance), device.isLockingWhiteBalanceWithCustomDeviceGainsSupported {
                var g = device.deviceWhiteBalanceGains(for: .init(temperature: temperature, tint: 0))
                let top = device.maxWhiteBalanceGain
                g.redGain = min(max(g.redGain, 1), top)
                g.greenGain = min(max(g.greenGain, 1), top)
                g.blueGain = min(max(g.blueGain, 1), top)
                device.setWhiteBalanceModeLocked(with: g)
            } else if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                device.whiteBalanceMode = .continuousAutoWhiteBalance
            }
        }
    }

    /// Lê os valores atuais para a tela e, se só parte da exposição foi fixada, ajusta o resto pela luz medida.
    private func tick() {
        guard let device else { return }
        if isAutomatic(.focus), !focusReserved { lensPosition = device.lensPosition }
        if isAutomatic(.aperture) { aperture = device.lensAperture }
        if isAutomatic(.whiteBalance) {
            let g = device.deviceWhiteBalanceGains
            if min(g.redGain, g.greenGain, g.blueGain) >= 1, max(g.redGain, g.greenGain, g.blueGain) <= device.maxWhiteBalanceGain {
                temperature = device.temperatureAndTintValues(for: g).temperature
            }
        }
        let exposure: Set<Parameter> = [.iso, .shutter, .aperture]
        if automatic.isSuperset(of: exposure) {
            iso = device.iso
            shutter = device.exposureDuration.seconds
            return
        }
        let free = automatic.intersection([.iso, .shutter])
        guard !free.isEmpty, !device.isAdjustingExposure, abs(device.exposureTargetOffset) > 0.15 else { return }
        // Corrige só parte do erro por vez, para não oscilar
        let gain = pow(2, -Double(min(max(device.exposureTargetOffset, -3), 3)) * 0.6)
        switch free {
        case [.iso]: iso = min(max(iso * Float(gain), isoRange.lowerBound), isoRange.upperBound)
        case [.shutter]: shutter = min(max(shutter * gain, shutterRange.lowerBound), exposureLimit)
        default:
            // Os dois livres (só a abertura fixa): tempo até o limite, e o resto no ISO
            let light = Double(iso) * shutter * gain
            shutter = min(max(light / Double(isoRange.lowerBound), shutterRange.lowerBound), exposureLimit)
            iso = min(max(Float(light / shutter), isoRange.lowerBound), isoRange.upperBound)
        }
        configure { setCustomExposure($0) }
    }
}

/// Lentes à escolha. A troca automática para a lente macro fica sempre desligada: mudar de lente no meio da
/// captura muda o enquadramento e a nitidez, e confunde a fotogrametria.
nonisolated enum CaptureLens: String, CaseIterable, Identifiable, Sendable {
    case depth, main, crop2x, macro
    var id: String { rawValue }
    var title: String {
        switch self {
        case .depth: return "1× com profundidade"
        case .main: return "1×"
        case .crop2x: return "2×"
        case .macro: return "Macro 0,5×"
        }
    }
}

/// Painel de ajustes da câmera, usado nas telas de captura.
struct CameraTunerPanel: View {
    @Bindable var tuner: CameraTuner
    /// Só na câmera comum; o ARKit usa sempre a lente principal.
    var lenses: [CaptureLens] = []
    var lens: Binding<CaptureLens>?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let lens, lenses.count > 1 {
                    Picker("Lente", selection: lens) { ForEach(lenses) { Text($0.title).tag($0) } }
                        .pickerStyle(.segmented)
                    if lens.wrappedValue == .depth {
                        note("Mede a profundidade e dá a escala do objeto. Ajustar algo à mão passa para a lente 1×, sem profundidade.")
                    }
                }
                row(.focus, "Foco", value: tuner.lensPosition.formatted(.number.precision(.fractionLength(2)))) {
                    Slider(value: .init(get: { tuner.lensPosition }, set: tuner.setLens), in: 0...1) {
                        Text("Foco")
                    } minimumValueLabel: { Image(systemName: "camera.macro") } maximumValueLabel: { Image(systemName: "mountain.2") }
                }
                row(.iso, "ISO", value: "\(Int(tuner.iso))") {
                    logSlider("ISO", Double(tuner.iso), Double(tuner.isoRange.lowerBound)...Double(tuner.isoRange.upperBound)) { tuner.setISO(Float($0)) }
                }
                row(.shutter, "Exposição", value: "1/\(Int((1 / max(tuner.shutter, 1e-6)).rounded())) s") {
                    logSlider("Exposição", tuner.shutter, tuner.shutterRange, tuner.setShutter)
                }
                if let range = tuner.apertureRange {
                    row(.aperture, "Abertura", value: "f/" + tuner.aperture.formatted(.number.precision(.fractionLength(1)))) {
                        Slider(value: .init(get: { tuner.aperture }, set: tuner.setAperture), in: range) { Text("Abertura") }
                    }
                    note("Número f maior deixa mais partes do objeto em foco, mas pede mais luz.")
                } else if tuner.aperture > 0 {
                    HStack {
                        Text("Abertura").font(.subheadline.bold())
                        Spacer()
                        Text("f/\(tuner.aperture.formatted(.number.precision(.fractionLength(1)))) (fixa nesta lente)").font(.caption).foregroundStyle(.secondary)
                    }
                    note("Para mais partes em foco, use o empilhamento de foco ou afaste a câmera.")
                }
                row(.whiteBalance, "Balanço de branco", value: "\(Int(tuner.temperature / 50) * 50) K") {
                    Slider(value: .init(get: { min(max(tuner.temperature, 2500), 8000) }, set: tuner.setTemperature), in: 2500...8000) { Text("Balanço de branco") }
                }
                if tuner.isAutomatic(.iso), tuner.isAutomatic(.shutter), tuner.isAutomatic(.aperture) {
                    HStack {
                        Text("Claridade \(tuner.bias, specifier: "%+.1f")").font(.caption.monospacedDigit()).frame(width: 110, alignment: .leading)
                        Slider(value: $tuner.bias, in: -2...2, step: 0.25) { Text("Claridade") }
                    }
                }
                Divider()
                HStack {
                    Text("Empilhamento de foco").font(.subheadline.bold())
                    Spacer()
                    Picker("Empilhamento de foco", selection: $tuner.stackCount) {
                        Text("Desligado").tag(1)
                        ForEach([3, 5, 7], id: \.self) { Text("\($0) fotos").tag($0) }
                    }
                    .labelsHidden()
                    .disabled(!tuner.supports(.focus))
                }
                if tuner.stackCount > 1 {
                    note("Cada foto vira \(tuner.stackCount), com focos diferentes, juntadas numa só. Fique parado (ou pare o prato) a cada disparo; um tripé ajuda.")
                }
                Toggle("Evitar foto tremida (até 1/120 s)", isOn: $tuner.limitsMotionBlur)
                Toggle("Descartar fotos sem nitidez", isOn: $tuner.rejectsBlurry)
                HStack {
                    Button("Travar como está", systemImage: "lock") { tuner.lockCurrentValues() }
                    Spacer()
                    Button("Tudo automático", systemImage: "arrow.counterclockwise") { tuner.resetToAutomatic() }
                        .disabled(tuner.isFullyAutomatic && tuner.bias == 0)
                }
                .buttonStyle(.bordered)
                .font(.caption)
            }
            .padding(14)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxWidth: 480, maxHeight: 380)
        .background(.regularMaterial, in: .rect(cornerRadius: 16))
        .tint(.accentColor)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func row(_ p: CameraTuner.Parameter, _ title: String, value: String, @ViewBuilder control: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.subheadline.bold())
                Text(value).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                Toggle("Auto", isOn: .init(get: { tuner.isAutomatic(p) }, set: { tuner.setAutomatic(p, $0) }))
                    .font(.caption)
                    .fixedSize()
                    .accessibilityLabel("\(title) automático")
            }
            control().disabled(tuner.isAutomatic(p))
        }
        .disabled(!tuner.supports(p))
    }

    /// ISO e tempo dobram a cada passo de luz: a escala logarítmica dá o mesmo espaço a cada passo.
    private func logSlider(_ title: String, _ value: Double, _ range: ClosedRange<Double>, _ set: @escaping (Double) -> Void) -> some View {
        Slider(value: .init(get: { log2(min(max(value, range.lowerBound), range.upperBound)) }, set: { set(pow(2, $0)) }),
               in: log2(range.lowerBound)...log2(range.upperBound)) { Text(title) }
    }
}
