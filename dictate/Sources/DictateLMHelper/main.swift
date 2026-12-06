import Foundation
import Speech

private struct HelperRequest: Codable {
    let locale: String
    let identifier: String
    let phrases: [String]
}

private struct HelperResponse: Codable {
    let modelBase64: String?
    let vocabBase64: String?
    let error: String?
}

@main
struct DictateLMHelperMain {
    private static func writeResponse(_ resp: HelperResponse) {
        if let data = try? JSONEncoder().encode(resp) {
            try? FileHandle.standardOutput.write(contentsOf: data)
        }
    }

    static func main() async {
        let inputData = FileHandle.standardInput.readDataToEndOfFile()
        guard let req = try? JSONDecoder().decode(HelperRequest.self, from: inputData), !req.phrases.isEmpty else {
            writeResponse(HelperResponse(modelBase64: nil, vocabBase64: nil, error: "Invalid request or empty phrase list"))
            exit(2)
        }
        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dictate-lm-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        do {
            try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
            let trainURL = workDir.appendingPathComponent("training-data.bin")
            let modURL = workDir.appendingPathComponent("model.lm")
            let vocURL = workDir.appendingPathComponent("vocab.lm")

            let data = SFCustomLanguageModelData(locale: Locale(identifier: req.locale),
                                                 identifier: req.identifier, version: "1")
            for phrase in req.phrases {
                data.insert(phraseCount: SFCustomLanguageModelData.PhraseCount(phrase: phrase, count: 10))
            }
            try await data.export(to: trainURL)
            let cfg = SFSpeechLanguageModel.Configuration(languageModel: modURL, vocabulary: vocURL)
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                SFSpeechLanguageModel.prepareCustomLanguageModel(for: trainURL, configuration: cfg, ignoresCache: true) { err in
                    if let err { cont.resume(throwing: err) }
                    else { cont.resume() }
                }
            }
            let modData = try Data(contentsOf: modURL)
            let vocData = try? Data(contentsOf: vocURL)
            writeResponse(HelperResponse(modelBase64: modData.base64EncodedString(),
                                         vocabBase64: vocData?.base64EncodedString(),
                                         error: nil))
        } catch {
            writeResponse(HelperResponse(modelBase64: nil, vocabBase64: nil, error: "\(error)"))
            exit(1)
        }
    }
}
