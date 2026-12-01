import XCTest
@testable import VoiceFlow

final class SpeechOutputTests: XCTestCase {
    func testSentenceTerminators() {
        for mark in [".", "!", "?", "…", "\n"] {
            let sentence = "To jest wystarczająco długie zdanie" + mark
            let result = SpeechOutput.splitSentences(buffer: sentence + " Dalej")
            XCTAssertEqual(result.complete, [sentence.trimmingCharacters(in: .newlines)])
            XCTAssertEqual(result.rest, "Dalej")
        }
    }
    func testWordEndingInMIsNotAbbreviation() {
        let text = "To jest wystarczająco duży dom."
        XCTAssertEqual(SpeechOutput.splitSentences(buffer: text).complete, [text])
    }
    func testDecimalNumbersAndTime() {
        let text = "Spotkajmy się o 12.30, dystans wynosi 2.5 kilometra."
        XCTAssertEqual(SpeechOutput.splitSentences(buffer: text).complete, [text])
    }
    func testPolishAbbreviations() {
        for abbreviation in ["np.", "tzn.", "itd.", "itp.", "ok.", "godz.", "ul.", "m.in.", "tj."] {
            let text = "To jest wystarczająco długi początek \(abbreviation) dalsza część."
            XCTAssertEqual(SpeechOutput.splitSentences(buffer: text).complete, [text], abbreviation)
        }
    }
    func testAbbreviationRequiresWordBoundary() {
        XCTAssertEqual(SpeechOutput.splitSentences(buffer: "Bardzo długa odpowiedź o komputerach i laptop.").complete.count, 1)
    }
    func testShortSentenceMergesWithNext() {
        let text = "Tak. To jest wystarczająco długa odpowiedź."
        XCTAssertEqual(SpeechOutput.splitSentences(buffer: text).complete, [text])
        XCTAssertEqual(SpeechOutput.splitSentences(buffer: "Tak.").rest, "Tak.")
    }
    func testTrailingRemainderAndPunctuationCluster() {
        let result = SpeechOutput.splitSentences(buffer: "To jest wystarczająco długa odpowiedź?!… Jeszcze bez końca")
        XCTAssertEqual(result.complete, ["To jest wystarczająco długa odpowiedź?!…"])
        XCTAssertEqual(result.rest, "Jeszcze bez końca")
    }
    func testStreamingAtEveryCharacter() {
        let text = "O godzinie 12.30 dostaniesz np. 2.5 kilograma produktu. Następne zdanie także ma wystarczającą długość!"
        var buffer = ""
        var complete: [String] = []
        for character in text {
            buffer.append(character)
            let result = SpeechOutput.splitSentences(buffer: buffer)
            complete += result.complete
            buffer = result.rest
        }
        XCTAssertEqual(complete, ["O godzinie 12.30 dostaniesz np. 2.5 kilograma produktu.", "Następne zdanie także ma wystarczającą długość!"])
        XCTAssertEqual(buffer, "")
    }
    func testNewlineAndEmptyInput() {
        XCTAssertEqual(SpeechOutput.splitSentences(buffer: "Tak\nDalej").complete, ["Tak"])
        XCTAssertEqual(SpeechOutput.splitSentences(buffer: "Tak.\nDalej").complete, ["Tak."])
        XCTAssertEqual(SpeechOutput.splitSentences(buffer: "").rest, "")
        XCTAssertEqual(SpeechOutput.splitSentences(buffer: "\n\n").complete, [])
    }
    func testElevenLabsRequest() throws {
        let request = SpeechOutput.elevenLabsRequest(text: "Cześć", key: "fake", voiceID: "voice")
        XCTAssertEqual(request.url?.absoluteString, "https://api.elevenlabs.io/v1/text-to-speech/voice/stream?output_format=pcm_24000")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "xi-api-key"), "fake")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: String])
        XCTAssertEqual(json, ["text": "Cześć", "model_id": "eleven_flash_v2_5", "language_code": "pl"])
    }
    func testOpenAIRequest() throws {
        let request = SpeechOutput.openAIRequest(text: "Witaj", key: "fake")
        XCTAssertEqual(request.url?.absoluteString, "https://api.openai.com/v1/audio/speech")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fake")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: String])
        XCTAssertEqual(json["model"], "gpt-4o-mini-tts")
        XCTAssertEqual(json["voice"], "coral")
        XCTAssertEqual(json["input"], "Witaj")
        XCTAssertEqual(json["response_format"], "pcm")
        XCTAssertEqual(json["instructions"], "Mów naturalnie po polsku, spokojnie i zwięźle.")
    }
    func testPCMConversion() {
        XCTAssertEqual(SpeechOutput.pcmFloats(Data([0, 0, 0, 128, 255, 127, 0, 64, 0, 192])), [0, -1, 32767 / Float(32768), 0.5, -0.5])
        XCTAssertEqual(SpeechOutput.pcmFloats(Data()), [])
        XCTAssertEqual(SpeechOutput.pcmFloats(Data([255])), [])
    }
}
