import Foundation

// MARK: - Bundled images

/// A UF2 image shipped inside the app bundle.
///
/// Console bundles the firmware of its own version so the pair can never be
/// mismatched by a user who updates one and not the other.  See CLAUDE.md >
/// Releases for how the images get here.
struct FirmwareImage: Equatable {
    let chip: BootloaderBoard.Chip
    let url: URL
    let version: FirmwareVersion

    /// Locates the bundled image for a chip.
    ///
    /// Throws `bundledImageStale` when the image's version does not match the
    /// app's, which catches a release that bumped `MARKETING_VERSION` and
    /// forgot to refresh the `.uf2` files.  Failing loudly in development is
    /// the entire point: a stale image would otherwise ship and quietly
    /// downgrade every device it touched.
    static func bundled(for chip: BootloaderBoard.Chip,
                        in bundle: Bundle = .main) throws -> FirmwareImage {
        let candidates = (bundle.urls(forResourcesWithExtension: "uf2", subdirectory: "Firmware") ?? [])
            + (bundle.urls(forResourcesWithExtension: "uf2", subdirectory: nil) ?? [])

        guard let url = candidates.first(where: {
            $0.lastPathComponent.contains("-\(chip.assetToken)-")
        }) else {
            throw FirmwareInstallError.imageMissing(chip.displayName)
        }

        guard let version = versionFromAssetName(url.lastPathComponent) else {
            throw FirmwareInstallError.imageMissing(chip.displayName)
        }

        if let expected = FirmwareVersion.expected, version != expected {
            throw FirmwareInstallError.bundledImageStale(bundled: version.description,
                                                         expected: expected.description)
        }

        return FirmwareImage(chip: chip, url: url, version: version)
    }

    /// Pulls "1.1.7" out of "DSPi-RP2350-v1.1.7.uf2".
    static func versionFromAssetName(_ name: String) -> FirmwareVersion? {
        guard let marker = name.range(of: "-v", options: .backwards) else { return nil }
        let tail = name[marker.upperBound...].replacingOccurrences(of: ".uf2", with: "")
        return FirmwareVersion(tail)
    }
}

// MARK: - Errors

enum FirmwareInstallError: Error, Equatable {
    case noBoardFound
    case multipleBoards(Int)
    case volumeNotMounted(String)
    case imageMissing(String)
    case bundledImageStale(bundled: String, expected: String)
    case writeFailed(String)
    case deviceDidNotReturn
    case versionMismatch(expected: String, got: String)
    /// Another DSPi Link session held the device lock, so the device was
    /// never asked to restart.
    case deviceLocked

    /// One sentence fit to show a user.
    var message: String {
        switch self {
        case .noBoardFound:
            return "No board in bootloader mode was found. Hold the BOOTSEL button while plugging the board in."
        case .multipleBoards(let count):
            return "\(count) boards are in bootloader mode. Disconnect all but the one you want to update."
        case .volumeNotMounted(let name):
            return "The board is connected but its \(name) drive has not appeared. If macOS asked for permission to access removable volumes, allow it and try again."
        case .imageMissing(let chip):
            return "This build of DSPi Console does not include firmware for the \(chip)."
        case .bundledImageStale(let bundled, let expected):
            return "The bundled firmware is version \(bundled) but this Console expects \(expected). The app was built incorrectly; do not install it."
        case .writeFailed(let detail):
            return "Writing the firmware failed: \(detail)"
        case .deviceDidNotReturn:
            return "The firmware was written but the device did not reappear. Unplug it, plug it back in, and check whether it works."
        case .versionMismatch(let expected, let got):
            return "The device came back running firmware \(got) instead of \(expected)."
        case .deviceLocked:
            return "\(DeviceLock.lockedMessage). Try again when it has finished."
        }
    }
}

// MARK: - Verification

/// Waits for a DSPi to enumerate after a flash and reports the version it
/// claims.  A protocol so tests can verify without hardware.
protocol FirmwareVerifying {
    func awaitDeviceVersion(timeout: TimeInterval) -> FirmwareVersion?
}

/// Polls the live view model.  Called from the installer's background queue,
/// so each read hops to the main thread where the published state is written.
struct ViewModelFirmwareVerifier: FirmwareVerifying {
    let vm: DSPViewModel

    func awaitDeviceVersion(timeout: TimeInterval) -> FirmwareVersion? {
        // The main.sync below deadlocks instantly if this ever runs on the
        // main queue; make that mistake loud rather than a hang.
        dispatchPrecondition(condition: .notOnQueue(.main))
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let version: FirmwareVersion? = DispatchQueue.main.sync {
                // deviceFirmwareVersion, not only a connected board's: a board
                // flashed back to 1.1.6 or older is never attached, and only its
                // probed version can confirm the write.
                return vm.deviceFirmwareVersion
            }
            if let version { return version }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return nil
    }
}

// MARK: - Installer

/// Whether any installer is mid-install, so the hub does not auto-connect a
/// Wi-Fi board while the installer waits for the flashed one to come back.
final class FirmwareInstallActivity {
    static let shared = FirmwareInstallActivity()
    private let lock = NSLock()
    private var active = Set<ObjectIdentifier>()

    var isActive: Bool { lock.lock(); defer { lock.unlock() }; return !active.isEmpty }

    func set(_ installer: ObjectIdentifier, active on: Bool) {
        lock.lock(); defer { lock.unlock() }
        if on { active.insert(installer) } else { active.remove(installer) }
    }
}

enum FirmwareInstallState: Equatable {
    case idle
    /// Nothing in BOOTSEL yet.
    case waitingForBoard
    /// Board on the bus but its drive has not mounted.  Ordinary for a second
    /// or two after it appears, so this is a waiting state, not a failure.
    case waitingForVolume(BootloaderBoard.Chip)
    /// Exactly one board, volume mounted, ready to be written when the user says so.
    case ready(BootloaderBoard)
    /// Writing, with the fraction of the image sent so far.
    case writing(Double)
    /// Bytes are out and the board is rebooting; waiting for it to enumerate.
    case waitingForDevice
    case verified(FirmwareVersion)
    case failed(FirmwareInstallError)
}

extension FirmwareInstallState {
    /// A board is in BOOTSEL or being written, or the flashed one is coming
    /// back.  Merely watching for a board (`.waitingForBoard`) does not count.
    var holdsABoard: Bool {
        switch self {
        case .idle, .waitingForBoard, .verified, .failed: return false
        case .waitingForVolume, .ready, .writing, .waitingForDevice: return true
        }
    }
}

/// Detects a board in BOOTSEL, writes the bundled UF2 to it, and confirms the
/// device came back running what we wrote.
///
/// Deliberately does none of the deciding: it never flashes on its own, never
/// chooses between two attached boards, and never touches presets.  Callers
/// own the confirmation UI.  Used by the Getting Started wizard, by
/// Tools > Firmware Update, and by the version-mismatch banner.
final class FirmwareInstaller: ObservableObject {
    @Published private(set) var state: FirmwareInstallState = .idle {
        didSet { publishActivity() }
    }
    /// Between beginWatching and stopWatching.
    private var watching = false {
        didSet { publishActivity() }
    }

    /// Tells the hub not to auto-connect a Wi-Fi board while this installer
    /// is committed to an update or holds a board, so the device it verifies
    /// is the flashed one.  An open window that is only watching does not count.
    private func publishActivity() {
        let active = armed || ((watching || installing) && state.holdsABoard)
        FirmwareInstallActivity.shared.set(ObjectIdentifier(self), active: active)
    }

    deinit { FirmwareInstallActivity.shared.set(ObjectIdentifier(self), active: false) }

    /// Fraction of the image that must be out before a write error is read as
    /// the board rebooting rather than as a failure.  The RP2 ROM loader
    /// reboots itself as it takes the last blocks, so the volume disappears
    /// underneath the final write; every UF2 flasher that reports that as an
    /// error is wrong.  Paired with a check that the volume really did vanish,
    /// so an early genuine failure still surfaces.
    static let rebootThreshold = 0.95

    /// How long to wait for the board to come back after a write.  Covers the
    /// reboot, USB re-enumeration, and the app's own reconnect and platform
    /// fetch; generous on purpose, because timing out after a flash that
    /// actually worked tells the user their device is broken when it is not.
    static let verifyTimeout: TimeInterval = 30

    /// Write chunk size.  Small enough that a typical image produces a few
    /// dozen progress updates; 64 KB moved the bar in seven jumps, which read
    /// as a stall rather than progress.
    static let writeChunkSize = 16 * 1024

    /// How long a board may sit on the USB bus with no drive before we call it
    /// a failure.  The mount always lags enumeration; treating that gap as an
    /// error meant a board plugged in while the window was open was rejected
    /// a moment before its drive appeared.
    static let volumeWaitTimeout: TimeInterval = 8

    /// Whether a write error means the board rebooted, which is the ordinary
    /// ending, rather than that the write failed.
    ///
    /// Two independent signals, either sufficient: nearly all the bytes are
    /// out, or the volume has actually disappeared.  The fraction alone would
    /// miss a board that resets early; the mount check alone would miss the
    /// window where the volume is on its way out but still stat-able.
    static func isRebootSignal(fractionWritten: Double, volumeStillMounted: Bool) -> Bool {
        fractionWritten >= rebootThreshold || !volumeStillMounted
    }

    private let locator: BootloaderLocating
    private let verifier: FirmwareVerifying
    private let imageProvider: (BootloaderBoard.Chip) throws -> FirmwareImage
    private let now: () -> Date
    private let queue = DispatchQueue(label: "com.foxdac.firmware-install")

    /// Set once `install` begins and cleared only by `reset()`.  While it is
    /// set, detection stops touching the state: mid-write because the board
    /// disappearing is the expected reboot, and afterwards because the outcome
    /// - `.verified` or a `.failed` - must stay on screen rather than being
    /// overwritten by the next poll tick.  Before an install, detection stays
    /// live: a failure it reported is only ever a description of what is
    /// plugged in right now, and must give way when that changes.
    private var installing = false {
        didSet { publishActivity() }
    }

    /// When the current board was first seen without a drive.
    private var volumeWaitStarted: Date?

    /// The user has committed to an update, so the next ready board is written
    /// without asking again.  Kept here rather than in the view because the
    /// board may be ready before the user commits, or commit before the board
    /// is ready, and only one of those two orders is a state *change*.
    private var armed = false {
        didSet { publishActivity() }
    }

    init(locator: BootloaderLocating,
         verifier: FirmwareVerifying,
         imageProvider: @escaping (BootloaderBoard.Chip) throws -> FirmwareImage
            = { try FirmwareImage.bundled(for: $0) },
         now: @escaping () -> Date = Date.init) {
        self.locator = locator
        self.verifier = verifier
        self.imageProvider = imageProvider
        self.now = now
    }

    // MARK: Detection

    /// Begin watching for boards.  `state` tracks what is attached until
    /// `install` is called.
    func beginWatching() {
        watching = true
        locator.onChange = { [weak self] boards in
            self?.applyBoards(boards)
        }
        locator.start()
        applyBoards(locator.currentBoards())
    }

    func stopWatching() {
        watching = false
        locator.onChange = nil
        locator.stop()
    }

    /// Returns a finished installer to detection so another update can run.
    ///
    /// The outcome of an install - `.verified` or `.failed` - is deliberately
    /// frozen so the user gets to read it; this is the one door back out, and
    /// it is only opened by an explicit user action (Try Again, Update Another
    /// Board) or a fresh window.  It clears the commitment along with the
    /// freeze: a second board is a second decision, never covered by the
    /// first click.  Refused mid-install, where there is no outcome yet to
    /// dismiss and detection must stay off.
    func reset() {
        switch state {
        case .writing, .waitingForDevice: return
        default: break
        }
        installing = false
        armed = false
        volumeWaitStarted = nil
        applyBoards(locator.currentBoards())
    }

    /// Maps what is attached onto a state.
    ///
    /// Stops entirely once an install has begun: mid-write the board
    /// vanishing is the expected reboot, and afterwards the outcome must hold
    /// until `reset()`.  Until then it always runs, including over a failure
    /// it reported itself, so a board whose drive shows up late recovers on
    /// its own.
    private func applyBoards(_ boards: [BootloaderBoard]) {
        guard !installing else { return }

        let next: FirmwareInstallState
        switch boards.count {
        case 0:
            volumeWaitStarted = nil
            next = .waitingForBoard
        case 1:
            if boards[0].volumeURL != nil {
                volumeWaitStarted = nil
                next = .ready(boards[0])
            } else {
                // The drive mounts a moment after the board enumerates, so
                // hold in a waiting state and only call it a failure once it
                // is clear the drive is not coming.
                let started = volumeWaitStarted ?? now()
                volumeWaitStarted = started
                next = now().timeIntervalSince(started) >= Self.volumeWaitTimeout
                    ? .failed(.volumeNotMounted(boards[0].chip.volumeName))
                    : .waitingForVolume(boards[0].chip)
            }
        default:
            volumeWaitStarted = nil
            next = .failed(.multipleBoards(boards.count))
        }
        publish(next)

        // Committed before the board arrived: write it now that it is here.
        if armed, case .ready(let board) = next { install(board) }
    }

    // MARK: Install

    /// Records the user's decision to update, and writes as soon as there is a
    /// board to write to - immediately if one is already ready.
    ///
    /// This is the only way callers should start an install.  Waiting for
    /// `.ready` to *arrive* misses the common case where the board was plugged
    /// in first and the state is already `.ready` when the user clicks.
    func installWhenReady() {
        armed = true
        if case .ready(let board) = state { install(board) }
    }

    /// Whether an update has been committed to but not yet started.
    var isArmed: Bool { armed }

    /// Abandons a committed update before anything is written, reporting why
    /// (the device could not be restarted into the bootloader).  Frozen like
    /// any other failure until `reset()`.
    func abandon(_ error: FirmwareInstallError) {
        guard !installing else { return }
        armed = false
        installing = true
        publish(.failed(error))
    }

    /// Writes the bundled image for `board` and verifies the result.
    /// Call only from a state of `.ready`, after the user has confirmed.
    func install(_ board: BootloaderBoard) {
        guard !installing else { return }

        // The commitment is consumed here, success or not.  Left standing, a
        // pre-write failure would retrigger the install on every poll tick,
        // and a later board would be flashed on a decision made about an
        // earlier one.
        armed = false

        // Frozen from the first possible failure, not from the first byte:
        // detection would otherwise overwrite an error like a missing image
        // with `.ready` on the next tick, since the board is still attached.
        installing = true

        guard let volumeURL = board.volumeURL else {
            publish(.failed(.volumeNotMounted(board.chip.volumeName)))
            return
        }

        let image: FirmwareImage
        do {
            image = try imageProvider(board.chip)
        } catch let error as FirmwareInstallError {
            publish(.failed(error))
            return
        } catch {
            publish(.failed(.writeFailed(error.localizedDescription)))
            return
        }

        publish(.writing(0))

        queue.async { [weak self] in
            guard let self else { return }
            do {
                try self.writeImage(image, to: volumeURL) { fraction in
                    self.publish(.writing(fraction))
                }
            } catch let error as FirmwareInstallError {
                self.publish(.failed(error))
                return
            } catch {
                self.publish(.failed(.writeFailed(error.localizedDescription)))
                return
            }

            self.publish(.waitingForDevice)

            // The copy returning proves nothing.  Success is the device coming
            // back and telling us it is running what we wrote.
            guard let reported = self.verifier.awaitDeviceVersion(timeout: Self.verifyTimeout) else {
                self.publish(.failed(.deviceDidNotReturn))
                return
            }
            guard reported == image.version else {
                self.publish(.failed(.versionMismatch(expected: image.version.description,
                                                      got: reported.description)))
                return
            }
            self.publish(.verified(reported))
        }
    }

    /// Streams the image onto the volume in chunks, reporting progress.
    ///
    /// Returns normally when the board reboots mid-write, which is the ordinary
    /// ending: past `rebootThreshold`, or once the volume has actually gone, a
    /// write error means the ROM loader took the last block and reset. Before
    /// that, an error is a real failure and is thrown.
    private func writeImage(_ image: FirmwareImage,
                            to volumeURL: URL,
                            progress: @escaping (Double) -> Void) throws {
        let fm = FileManager.default
        let total = ((try? fm.attributesOfItem(atPath: image.url.path)[.size]) as? NSNumber)?.intValue ?? 0
        let destination = volumeURL.appendingPathComponent(image.url.lastPathComponent)

        guard let source = try? FileHandle(forReadingFrom: image.url) else {
            throw FirmwareInstallError.writeFailed("could not read the bundled image")
        }
        defer { try? source.close() }

        guard fm.createFile(atPath: destination.path, contents: nil),
              let sink = try? FileHandle(forWritingTo: destination) else {
            throw FirmwareInstallError.writeFailed("could not open \(volumeURL.lastPathComponent) for writing")
        }

        var written = 0
        while true {
            let chunk: Data
            do {
                chunk = try source.read(upToCount: Self.writeChunkSize) ?? Data()
            } catch {
                // A failed read must not be mistaken for end-of-file: falling
                // out of the loop here would flash a truncated image and then
                // report only that the device never came back.
                throw FirmwareInstallError.writeFailed("could not read the bundled image")
            }
            if chunk.isEmpty { break }

            do {
                try sink.write(contentsOf: chunk)
            } catch {
                let fraction = total > 0 ? Double(written) / Double(total) : 0
                if Self.isRebootSignal(fractionWritten: fraction,
                                       volumeStillMounted: fm.fileExists(atPath: volumeURL.path)) {
                    return
                }
                throw FirmwareInstallError.writeFailed(error.localizedDescription)
            }

            written += chunk.count
            progress(total > 0 ? Double(written) / Double(total) : 0)
        }

        // Both can throw once the board has gone, and by here every byte is
        // out, so neither failure means anything.
        try? sink.synchronize()
        try? sink.close()
    }

    #if DEBUG
    /// Test hook: drives the state machine directly, and can mark a write as
    /// begun, so transitions that only happen mid-install are reachable
    /// without actually writing anything.
    func setStateForTesting(_ next: FirmwareInstallState, installing: Bool = false) {
        state = next
        self.installing = installing
    }
    #endif

    private func publish(_ next: FirmwareInstallState) {
        if Thread.isMainThread {
            guard state != next else { return }
            state = next
        } else {
            DispatchQueue.main.async { self.state = next }
        }
    }
}
