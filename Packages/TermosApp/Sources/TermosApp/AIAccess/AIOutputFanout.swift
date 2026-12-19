import Foundation
import TermosAI
import TermosSession

/// Redacts each output stream on its own, then sends the result to the agent's sink and the
/// watch tab in one order. A secret split by a chunk of the other stream is still matched.
actor AIOutputFanout {
    private let sink: any AIOutputSink
    private let feed: AIWatchFeed
    private var forAgent: [CommandOutputStream: AIStreamRedactor]
    private var forWatch: [CommandOutputStream: AIStreamRedactor]

    init(sink: any AIOutputSink, feed: AIWatchFeed, secrets: [String]) {
        self.sink = sink
        self.feed = feed
        let agent = AIStreamRedactor(secrets: secrets, replacement: AIStreamRedactor.agentReplacement)
        let watch = AIStreamRedactor(secrets: secrets)
        forAgent = [.stdout: agent, .stderr: agent]
        forWatch = [.stdout: watch, .stderr: watch]
    }

    func write(_ chunk: Data, from stream: CommandOutputStream) async {
        guard let agent = forAgent[stream]?.feed(chunk), let watch = forWatch[stream]?.feed(chunk) else { return }
        await emit(agent: agent, watch: watch)
    }

    func finish() async {
        for stream in [CommandOutputStream.stdout, .stderr] {
            guard let agent = forAgent[stream]?.finish(), let watch = forWatch[stream]?.finish() else { continue }
            await emit(agent: agent, watch: watch)
        }
    }

    private func emit(agent: Data, watch: Data) async {
        if !agent.isEmpty { sink.write(agent) }
        if !watch.isEmpty { await feed.push(watch) }
    }
}
