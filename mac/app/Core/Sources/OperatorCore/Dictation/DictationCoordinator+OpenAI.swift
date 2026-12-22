import Foundation
import NaturalLanguage

extension DictationCoordinator {
    private func liveJob(_ id: String) -> Job? {
        let job = pending?.id == id ? pending : finishingJob(id)
        guard let job, job.remote != nil, !job.resultHandled, !job.processingFinal, job.fallback == nil else { return nil }
        return job
    }

    func startOpenAI(_ job: Job) {
        guard let recording = job.remote, job.fallback == nil else { return }
        guard let client = openAIClient else { failOpenAI(job, .missing); return }
        let id = job.id
        let english = job.language == "en"
        let words = job.dictionary
        let preview: @Sendable (String) async -> Void = { [weak self] text in
            await self?.previewOpenAI(id, text)
        }
        let show = job.snapshot.streamText
        let mode = job.snapshot.openAIMode
        job.recognition = Task { [weak self] in
            do {
                let text = try await client.run(mode: mode, recording: recording, english: english, words: words, preview: show ? preview : nil)
                guard !Task.isCancelled, let self, let job = self.liveJob(id), let audio = job.audio else { return }
                self.finishOpenAI(job, audio, text: text)
            } catch {
                guard !Task.isCancelled, let self, let job = self.liveJob(id) else { return }
                self.failOpenAI(job, error as? OpenAIError ?? .service)
            }
        }
    }

    private func previewOpenAI(_ id: String, _ text: String) {
        guard let job = liveJob(id), pending === job, status == .recording else { return }
        handle(HelperEvent("streamText", engine: .speech, ["requestId": .string(id), "text": .string(text)]))
    }

    func closeOpenAI(_ job: Job) {
        guard job.remote != nil else { return }
        job.deadline?.cancel()
        job.deadline = nil
        job.recognition?.cancel()
        job.recognition = nil
        openAIAudio.remove(job.id)
        if pending === job {
            liveText = ""
            apply(overlayMachine.clearPreview())
        }
    }

    func stopOpenAI(_ job: Job, _ audio: RecordedAudio) {
        guard !job.processingFinal, job.deadline == nil else { return }
        if pending === job { status = .transcribing; liveText = "" }
        if audio.samples == 0 || audio.speechEnd == 0 {
            job.fallback = nil
            finishOpenAI(job, audio, text: "")
        } else if let reason = job.fallback {
            failOpenAI(job, reason)
        } else {
            guard job.recognition != nil else { failOpenAI(job, .incomplete); return }
            let id = job.id
            job.deadline = clock.schedule(after: 20) { [weak self] in
                guard let self, let job = self.liveJob(id) else { return }
                self.failOpenAI(job, .timeout)
            }
            job.remote?.stop(samples: audio.samples, speechEnd: audio.speechEnd)
        }
    }

    func failOpenAI(_ job: Job, _ reason: OpenAIError) {
        guard !job.processingFinal, !job.resultHandled else { return }
        closeOpenAI(job)
        job.fallback = reason
        guard let audio = job.audio else {
            openAINotice = reason.message
            return
        }
        guard loaded == selected else {
            job.processingFinal = true
            let message = reason.message + " Local speech recognition is unavailable. Check the recording in Transcriptions."
            openAINotice = message
            handle(HelperEvent("error", engine: .speech, ["requestId": .string(job.id), "message": .string(message)]))
            return
        }
        openAINotice = "Using this Mac for transcription. " + reason.message
        finishOpenAI(job, audio, text: nil)
    }

    func deliverOpenAIText(_ job: Job, text: String) {
        let language = job.language == "auto" ? NLLanguageRecognizer.dominantLanguage(for: text)?.rawValue ?? "auto" : job.language
        handle(HelperEvent("result", engine: .speech, [
            "requestId": .string(job.id), "text": .string(text), "language": .string(language),
            "duration": .number(Double(job.audio?.samples ?? 0) / 16000), "recognition": .string(text),
            "recognitionSource": .string(RemoteProvider.openAI.name)
        ]))
    }

    private func finishOpenAI(_ job: Job, _ audio: RecordedAudio, text: String?) {
        guard !job.processingFinal else { return }
        job.processingFinal = true
        closeOpenAI(job)
        job.openAITranscript = text
        // Never wait for a model download to deliver an accepted transcript.
        if let text, text.isEmpty || loaded != selected {
            deliverOpenAIText(job, text: text)
        } else {
            transcribe(job, audio)
            stateChanged()
        }
    }
}
