import SwiftUI

private final class PlaybackMeter: ObservableObject {
    @Published var statistics = AudioStatistics(
        bufferedMilliseconds: 0, underruns: 0, droppedMilliseconds: 0
    )
    private var timer: Timer?

    deinit { timer?.invalidate() }

    func start(audio: AudioPlayer, server: AudioServer) {
        guard timer == nil else { return }
        server.refreshPlaybackStatus()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self, weak audio, weak server] _ in
            guard let self, let audio, let server else { return }
            server.refreshPlaybackStatus()
            self.statistics = audio.statistics()
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }
}

struct ContentView: View {
    @ObservedObject var server: AudioServer
    @ObservedObject var audio: AudioPlayer
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("volume") private var volume = 1.0
    @AppStorage("bufferMilliseconds") private var bufferMilliseconds = 30.0
    @StateObject private var meter = PlaybackMeter()

    private var status: String {
        guard server.isConnected else { return "Waiting for PC…" }
        return server.isPlaying ? "Playing" : "Connected"
    }

    private var format: String {
        guard let rate = server.streamRate, let channels = server.streamChannels else { return "—" }
        return "\(rate.formatted(.number.grouping(.never).precision(.fractionLength(0...2)))) Hz · \(channels) ch"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 32) {
            Spacer()
            VStack(alignment: .leading, spacing: 12) {
                Image(systemName: "cable.connector")
                    .font(.system(size: 36))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                Text(status)
                    .font(.largeTitle.bold())
                    .accessibilityAddTraits(.updatesFrequently)
                Text(verbatim: "USB port \(AudioServer.listenPort)")
                    .foregroundStyle(.secondary)
                Text(format)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Volume")
                    Spacer()
                    Text(volume, format: .percent.precision(.fractionLength(0)))
                        .foregroundStyle(.secondary)
                }
                Slider(value: $volume, in: 0...1)
                    .accessibilityLabel("Volume")
            }
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Delay buffer")
                    Spacer()
                    Text("\(Int(bufferMilliseconds)) ms")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Slider(value: $bufferMilliseconds, in: 10...200, step: 5)
                    .accessibilityLabel("Delay buffer")
                    .accessibilityValue("\(Int(bufferMilliseconds)) milliseconds")
            }
            Text("Buffered: \(Int(meter.statistics.bufferedMilliseconds.rounded())) ms · Underruns: \(meter.statistics.underruns) · Dropped: \(Int(meter.statistics.droppedMilliseconds.rounded())) ms")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
            if let issue = audio.issue {
                Text("Audio: \(issue)")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
            Spacer()
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
        .onAppear {
            applyControls()
            meter.start(audio: audio, server: server)
            UIApplication.shared.isIdleTimerDisabled = scenePhase == .active
        }
        .onDisappear {
            meter.stop()
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .onChange(of: scenePhase) { phase in
            UIApplication.shared.isIdleTimerDisabled = phase == .active
        }
        .onChange(of: volume) { _ in applyControls() }
        .onChange(of: bufferMilliseconds) { _ in applyControls() }
    }

    private func applyControls() {
        audio.setControls(volume: volume, bufferMilliseconds: bufferMilliseconds)
    }
}
