import Foundation

/// Czego chce wypowiedź skierowana do asystenta.
enum AssistantIntent: String, CaseIterable {
    case computerTask = "computer_task"
    case webQuestion = "web_question"
    case knowledgeQuestion = "knowledge_question"
    case quickAction = "quick_action"
    case editSelection = "edit_selection"
}

/// Router intencji na Jev (TypeSafe `jev-1.13.0`): wybór z zamkniętej listy z
/// rozkładem prawdopodobieństwa, 0,24–0,35 s na polskich komendach (zmierzone
/// 1.12.2026, 5/5 trafnych). Dzięki temu zadanie dla Codexa rusza od razu,
/// bez czekania, aż model językowy sam zdecyduje o narzędziu.
///
/// Router tylko PRZYSPIESZA. Brak klucza, błąd albo niska pewność = `nil`, a
/// decyzję podejmuje Claude przez tool use.
struct IntentRouter {
    static let endpoint = URL(string: "https://api.typesafe.ai/v1/systemone")!
    static let model = "jev-1.13.0"
    static let minimumConfidence = 0.7

    var apiKey: () -> String? = { APIKeys.shared.key(.typeSafe) }
    var session: URLSession = .shared

    struct Decision: Equatable {
        let intent: AssistantIntent
        let confidence: Double
    }

    static func criteria(hasSelection: Bool) -> [String: String] {
        var criteria: [String: String] = [
            AssistantIntent.computerTask.rawValue: "Operate apps, the browser or files on the computer: multi-step clicking or typing in apps, email, calendar, web apps, logged-in websites, organizing windows or files.",
            AssistantIntent.webQuestion.rawValue: "A question that needs fresh information from the internet: weather, news, prices, opening hours, sports results, anything that changes over time.",
            AssistantIntent.knowledgeQuestion.rawValue: "A question, calculation, translation or writing request answerable from general knowledge or reasoning, without the internet or the computer.",
            AssistantIntent.quickAction.rawValue: "One simple system action: open an app or a website, play or pause music, next track, change the volume.",
        ]
        if hasSelection {
            criteria[AssistantIntent.editSelection.rawValue] = "Rewrite, translate, shorten, fix or reformat the text the user has selected on screen."
        }
        return criteria
    }

    static func requestBody(utterance: String, hasSelection: Bool) -> [String: Any] {
        [
            "model": model,
            "state": ["utterance": utterance, "text_selected_on_screen": hasSelection],
            "questions": [
                "intent": [
                    "type": "choice",
                    "instructions": "Classify what the user (speaking Polish to a voice assistant on their Mac) wants.",
                    "criteria": criteria(hasSelection: hasSelection),
                ] as [String: Any],
            ],
        ]
    }

    /// Czysta funkcja: odpowiedź Jev → decyzja (albo `nil`, gdy niepewna/niepoprawna).
    static func decision(from data: Data, minimumConfidence: Double = IntentRouter.minimumConfidence) -> Decision? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let answers = object["answers"] as? [String: Any],
              let intent = answers["intent"] as? [String: Any],
              let choice = intent["choice"] as? String,
              let parsed = AssistantIntent(rawValue: choice) else { return nil }
        let confidence = (intent["confidence"] as? Double) ?? (intent["confidence"] as? NSNumber)?.doubleValue ?? 0
        guard confidence >= minimumConfidence else { return nil }
        return Decision(intent: parsed, confidence: confidence)
    }

    func classify(_ utterance: String, hasSelection: Bool) async -> Decision? {
        guard FlowSettings.jevEnabled, let key = apiKey(), !key.isEmpty else { return nil }
        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 1.5
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: Self.requestBody(utterance: utterance, hasSelection: hasSelection))
        let started = Date()
        do {
            let (data, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                DebugLog.write("Router", "Jev HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
                return nil
            }
            let decision = Self.decision(from: data)
            DebugLog.write("Router", String(format: "Jev: %@ (%.2f s)", decision.map { "\($0.intent.rawValue) \(String(format: "%.2f", $0.confidence))" } ?? "niepewny", Date().timeIntervalSince(started)))
            return decision
        } catch {
            DebugLog.write("Router", "Jev niedostępny: \(error.localizedDescription)")
            return nil
        }
    }
}
