import MediaPlayer
import ReaderLayout
import SwiftUI

/// The media keys of a keyboard, a headset's buttons, the Touch Bar and Now Playing in Control Centre, for every
/// open reader at once. The commands are registered once for the app; each goes to the reader whose voice is
/// reading, or else to the reader opened or brought forward last. What a command does is decided by
/// `MediaCommandRouter`: Play starts reading aloud from the place on screen with the voice as it is set now, or
/// goes on; Next and Previous step by a sentence or a paragraph, as chosen in Settings › Keys.
@MainActor
final class MediaKeys {
    static let shared = MediaKeys()

    private struct Attached {
        weak var model: ReaderModel?
        let settings: AppSettings
    }

    /// Open readers, the most recent last.
    private var readers: [Attached] = []
    private var registered = false

    /// A reader opened or came forward: it answers the media keys when no voice is reading elsewhere.
    func attach(_ model: ReaderModel, settings: AppSettings) {
        readers.removeAll { $0.model == nil || $0.model === model }
        readers.append(Attached(model: model, settings: settings))
        model.narrator.settingsForRemote = settings
        register()
        publishIdle()
    }

    func detach(_ model: ReaderModel) {
        readers.removeAll { $0.model == nil || $0.model === model }
        if readers.isEmpty, !registered { return }
        if readers.isEmpty { clearIdle() } else { publishIdle() }
    }

    /// The reader that gets a command now.
    private var target: Attached? {
        let live = readers.filter { $0.model != nil }
        return live.last { $0.model?.narrator.speaking == true } ?? live.last
    }

    /// Adds the app's handlers to the system's command centre, once.
    func register() {
        guard !registered else { return }
        registered = true
        let center = MPRemoteCommandCenter.shared()
        let pairs: [(MPRemoteCommand, MediaCommand)] = [
            (center.playCommand, .play), (center.pauseCommand, .pause), (center.togglePlayPauseCommand, .togglePlayPause),
            (center.nextTrackCommand, .nextTrack), (center.previousTrackCommand, .previousTrack),
        ]
        for (remote, command) in pairs {
            remote.isEnabled = true
            remote.addTarget { _ in
                MainActor.assumeIsolated { MediaKeys.shared.handle(command) }
            }
        }
    }

    /// Carries out one command; the system is told whether a reader took it.
    @discardableResult
    func handle(_ command: MediaCommand) -> MPRemoteCommandHandlerStatus {
        guard let target, let model = target.model else { return .noActionableNowPlayingItem }
        if AppLock.isLocked, !model.narrator.speaking { return .commandFailed }
        let voice = ReaderVoice(model: model, settings: target.settings)
        let action = MediaCommandRouter.send(command, to: voice, skip: KeySettings.shared.mediaSkip)
        return action == .nothing ? .commandFailed : .success
    }

    /// The voice stopped: the open reader stays the one the keys go to, so Play starts it again.
    func narratorStopped() {
        publishIdle()
    }

    /// Hides idle Now Playing details when the app locks, and restores them once unlocked.
    func lockChanged(locked: Bool) {
        if locked {
            clearIdle()
        } else {
            publishIdle()
        }
    }

    /// While a book is open and nothing is read, Now Playing names the book as paused, so Play on the keyboard
    /// or a headset reaches this app and starts reading. The Mac routes its media keys this way; on iPhone and
    /// iPad the system shows it once the app has played sound.
    private func publishIdle() {
        guard !AppLock.isLocked else {
            clearIdle()
            return
        }
        guard let target, let model = target.model, !model.narrator.speaking, let book = model.book else { return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: model.chapterTitle.isEmpty ? book.title : model.chapterTitle,
            MPMediaItemPropertyAlbumTitle: book.title,
            MPMediaItemPropertyArtist: book.author,
            MPNowPlayingInfoPropertyPlaybackRate: 0.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        #if os(macOS)
        MPNowPlayingInfoCenter.default().playbackState = .paused
        #endif
    }

    private func clearIdle() {
        guard target?.model?.narrator.speaking != true else { return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        #if os(macOS)
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        #endif
    }
}

/// One reader's voice as the media commands see it.
@MainActor
private final class ReaderVoice: MediaControllable {
    let model: ReaderModel
    let settings: AppSettings

    init(model: ReaderModel, settings: AppSettings) {
        self.model = model
        self.settings = settings
    }

    var mediaState: NarratorState {
        let narrator = model.narrator
        if !narrator.speaking { return .idle }
        return narrator.paused ? .paused : .playing
    }

    /// From the first sentence on the screen, as "Listen from here" reads.
    func startHere() {
        guard !AppLock.isLocked else { return }
        model.startListeningFromScreen(settings: settings)
    }

    func pause() { model.narrator.togglePause() }
    func resume() { model.narrator.togglePause() }

    func skip(_ direction: Int, by unit: MediaSkip) {
        let narrator = model.narrator, settings = settings
        Task { await narrator.skip(direction, settings: settings, paragraph: unit == .paragraph) }
    }
}
