import AVFoundation

/// Захоплення мікрофона через AVCaptureSession з автоматичним перемиканням пристроїв.
/// Будь-яка зміна середовища (відключення навушників, зміна дефолтного входу, помилка сесії)
/// призводить до перебудови сесії — запис при цьому не зупиняється, пауза заповнюється тишею.
final class MicCapture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    let ring = AudioRing(channels: 1)
    let level = LevelTap()
    /// Назва активного пристрою (nil — пристрій недоступний). Викликається з фонової черги.
    var onDeviceChange: ((String?) -> Void)?

    private let sessionQueue = DispatchQueue(label: "mic.session")
    private let sampleQueue = DispatchQueue(label: "mic.samples", qos: .userInteractive)
    private let normalizer = SampleNormalizer(outChannels: 1)
    private var session: AVCaptureSession?
    private var currentUID: String?
    private var preferredUID: String?
    private var wanted = false
    private var pending: DispatchWorkItem?
    private var pendingForce = false
    private var lastKick: UInt64 = 0
    private var observers: [NSObjectProtocol] = []

    override init() {
        super.init()
        let center = NotificationCenter.default
        let names: [(Notification.Name, Bool)] = [
            (AVCaptureDevice.wasDisconnectedNotification, false),
            (AVCaptureDevice.wasConnectedNotification, false),
            (AVCaptureSession.runtimeErrorNotification, true),
        ]
        for (name, force) in names {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.scheduleRebuild(after: 0.4, force: force)
            })
        }
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    func start(preferredUID: String?) {
        sessionQueue.async {
            self.preferredUID = preferredUID
            self.wanted = true
            self.level.touch()
            self.rebuild(force: true)
        }
    }

    func stop() {
        sessionQueue.async {
            self.wanted = false
            self.pending?.cancel()
            self.teardown()
            self.ring.clear()
        }
    }

    func setPreferred(uid: String?) {
        sessionQueue.async {
            self.preferredUID = uid
            if self.wanted { self.rebuild(force: false) }
        }
    }

    /// Викликати при зміні списку пристроїв / дефолтного входу.
    func environmentChanged() {
        scheduleRebuild(after: 0.4, force: false)
    }

    /// Примусовий перезапуск (watchdog: немає семплів). Не частіше ніж раз на 3 с.
    func kick() {
        sessionQueue.async {
            let now = DispatchTime.now().uptimeNanoseconds
            guard self.wanted, now - self.lastKick > 3_000_000_000 else { return }
            self.lastKick = now
            self.rebuild(force: true)
        }
    }

    private func scheduleRebuild(after delay: Double, force: Bool) {
        sessionQueue.async {
            guard self.wanted else { return }
            self.pending?.cancel()
            self.pendingForce = self.pendingForce || force
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let f = self.pendingForce
                self.pendingForce = false
                self.rebuild(force: f)
            }
            self.pending = item
            self.sessionQueue.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    private func pickDevice() -> AVCaptureDevice? {
        if let uid = preferredUID, !uid.isEmpty,
           let device = AVCaptureDevice(uniqueID: uid), device.isConnected {
            return device
        }
        return AudioDevices.defaultInputDevice()
    }

    private func teardown() {
        guard let session else { return }
        self.session = nil
        currentUID = nil
        session.outputs.forEach {
            ($0 as? AVCaptureAudioDataOutput)?.setSampleBufferDelegate(nil, queue: nil)
        }
        if session.isRunning { session.stopRunning() }
    }

    private func rebuild(force: Bool) {
        guard wanted else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            teardown()
            onDeviceChange?(nil)
            return
        }
        guard let device = pickDevice() else {
            teardown()
            onDeviceChange?(nil)
            scheduleRebuild(after: 2, force: false)
            return
        }
        if !force, let session, session.isRunning, currentUID == device.uniqueID {
            return
        }
        teardown()

        let newSession = AVCaptureSession()
        do {
            let input = try AVCaptureDeviceInput(device: device)
            guard newSession.canAddInput(input) else { throw RecorderError("canAddInput") }
            newSession.addInput(input)
        } catch {
            onDeviceChange?(nil)
            scheduleRebuild(after: 2, force: true)
            return
        }
        let output = AVCaptureAudioDataOutput()
        output.setSampleBufferDelegate(self, queue: sampleQueue)
        guard newSession.canAddOutput(output) else {
            scheduleRebuild(after: 2, force: true)
            return
        }
        newSession.addOutput(output)
        newSession.startRunning()
        session = newSession
        currentUID = device.uniqueID
        level.touch()
        onDeviceChange?(device.localizedName)
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        normalizer.process(sampleBuffer) { data, frames in
            level.push(data, count: frames)
            ring.write(data, frames: frames)
        }
    }
}
