import Foundation
import NaturalLanguage

/// A concrete, trusted micro-scenario seed assigned to one generation slot.
/// All static values originate from Prompti's curated scene tables rather than user input;
/// optional `creativeBrief` may hold a sanitized 1-line outline card from Stage-1 planning.
struct SlotScenarioPlan: Codable, Hashable, Sendable {
    var sceneID: String
    var subSetting: String
    var goal: String
    var angle: String
    var kind: QuestionKind
    var interactionPattern: String = ""
    var twist: String = ""
    var openingStyle: String = ""
    var creativeBrief: String? = nil

    /// Stable identifier stored in `GenerationMetadata.diversityKey` to prevent
    /// repeating the same micro-scenario across sessions for the same destination.
    var diversityKey: String {
        "\(sceneID)|\(subSetting)|\(goal)"
    }

    /// Compact advisory summary compatible with existing `diversityHint` consumers.
    var hintText: String {
        var base = "\(goal) at \(subSetting); explore \(angle)"
        if !interactionPattern.isEmpty { base += " via \(interactionPattern)" }
        if !twist.isEmpty { base += " (\(twist))" }
        if let brief = creativeBrief, !brief.isEmpty { base += " — \(brief)" }
        return "\(base) [prefer \(kind.rawValue)]"
    }
}

/// Assigns mutually exclusive, least-recently-used micro-scenarios across parallel
/// slots and historical sessions, combining setting/goal/angle with orthogonal
/// interactional, syntactic, and constraint dimensions to defeat LLM mode collapse.
enum DiversityPlanner {
    private struct SceneDimensions: Sendable {
        let subSettings: [String]
        let goals: [String]
        let angles: [String]
        let twists: [String]
    }

    private static let interactionPatterns: [String] = [
        "staff initiates with a quick clarifying question (size, style, or preference)",
        "requested option is unavailable; politely negotiate a practical alternative",
        "polite correction of a small misunderstanding or mix-up",
        "choosing between two concrete local options at a busy counter",
        "proactive request with a specific personal constraint",
        "checking a local house rule or procedure before proceeding",
        "politely declining an optional add-on or upsell",
        "confirming an exact detail (timing, payment, or direction) to avoid a mistake"
    ]

    private static let openingStyles: [String] = [
        "direct polite question without starting with 'Excuse me' / equivalent stock opener",
        "brief natural greeting followed by a concise statement of need",
        "confirmation check ('Is this...?' / 'Does this...?' pattern)",
        "polite conditional request ('If possible, ...' / 'Would it be okay to ...')",
        "concise natural response directly answering a local's remark",
        "specific comparison or either-or question",
        "short situational context clause before the request ('I am heading to..., so...')"
    ]

    private static let stopWords: Set<String> = [
        // English
        "the", "and", "for", "with", "that", "this", "from", "have", "what", "when", "where",
        "which", "would", "could", "should", "please", "thank", "thanks", "excuse", "sorry",
        "your", "here", "there", "they", "them", "some", "more", "very", "just", "like", "want",
        "need", "does", "dont", "cant", "into", "about", "after", "before", "until", "near",
        "take", "make", "give", "tell", "know", "ask", "say", "get", "one", "two", "you", "are",
        // Spanish / German / common function words
        "para", "como", "esta", "este", "pero", "porque", "donde", "puede", "puedo", "gracias",
        "por", "favor", "una", "con", "del", "los", "las", "que", "bitte", "danke", "kann",
        "ich", "sie", "wir", "ein", "eine", "einen", "der", "die", "das", "und", "oder", "hier",
        "dort", "nicht", "auch", "noch", "sehr", "haben", "sind", "wird", "wo",
        // CJK / Japanese / Korean / Russian ultra-common politeness/function tokens
        "请问", "谢谢", "可以", "这个", "那个", "一下", "什么", "怎么", "哪里", "有没有",
        "すみません", "ください", "お願い", "します", "ですか", "ますか", "これ", "それ", "どこ",
        "저기요", "주세요", "있나요", "어디", "감사합니다", "죄송합니다",
        "скажите", "пожалуйста", "спасибо", "можно", "где", "это", "как", "мне", "вас"
    ]

    private static let sceneMatrix: [String: SceneDimensions] = [
        "dining": SceneDimensions(
            subSettings: [
                "a casual neighborhood eatery",
                "a bakery or pastry counter",
                "a coffee or tea counter",
                "a street-food stall or market counter",
                "a sit-down local restaurant",
                "a dessert or sweet shop",
                "a takeaway lunch shop",
                "a bustling breakfast spot"
            ],
            goals: [
                "ask for a recommendation",
                "check ingredients or allergens",
                "customize temperature, spice, or portion",
                "confirm whether a dish is for sharing",
                "ask about waiting or seating procedure",
                "arrange takeaway or packing leftovers",
                "clarify an unfamiliar menu item",
                "request extra tableware, water, or napkins",
                "correct a minor order mix-up",
                "settle the bill or ask how payment works"
            ],
            angles: [
                "a dietary or preference constraint",
                "a choice between two local items",
                "polite greeting before making a request",
                "clarifying a local menu term",
                "a busy counter turn-taking exchange",
                "politely declining an add-on"
            ],
            twists: [
                "the seasonal special just sold out",
                "wanting less ice, milder spice, or sauce on the side",
                "ordering an extra portion for a travel companion",
                "paying by card or transit IC rather than cash",
                "asking to sit outdoors or away from a draft",
                "needing a quick takeaway before catching a train"
            ]
        ),
        "shopping": SceneDimensions(
            subSettings: [
                "a convenience store counter",
                "a neighborhood craft or souvenir shop",
                "a covered produce or food market",
                "a clothing or shoe boutique",
                "a pharmacy or daily-goods store",
                "a bookstore or stationery shop",
                "a specialty snack or tea merchant",
                "a department store gift floor"
            ],
            goals: [
                "ask for a different size, color, or quantity",
                "check whether an item can be sampled or tried on",
                "ask how to pack fragile goods for travel",
                "confirm accepted payment methods or receipts",
                "ask for a bag or decline extra packaging",
                "clarify what an unfamiliar product is used for",
                "compare two similar items",
                "ask where a specific item is located",
                "check exchange or gift-wrapping options",
                "confirm a purchase total politely"
            ],
            angles: [
                "asking permission before handling displayed goods",
                "a budget or luggage-size constraint",
                "clarifying a local product name",
                "politely deciding not to buy",
                "a small checkout misunderstanding",
                "a courteous counter greeting"
            ],
            twists: [
                "needing fragile items cushioned for a suitcase",
                "checking whether a display item is the last one in stock",
                "declining a paid shopping bag because you brought a tote",
                "buying a small gift and checking shelf-life or care instructions",
                "trying a different size or darker color from the back",
                "asking for an itemized receipt at checkout"
            ]
        ),
        "transit": SceneDimensions(
            subSettings: [
                "a rail ticket counter",
                "a ticket machine area",
                "a station platform",
                "a city bus stop or boarding door",
                "a transit transfer corridor",
                "a station information desk",
                "a ferry or tram boarding gate",
                "an airport express concourse"
            ],
            goals: [
                "confirm the right platform or direction",
                "distinguish express and local services",
                "top up or buy a transit pass",
                "ask where to transfer lines",
                "ask about luggage space or storage lockers",
                "confirm how many stops remain",
                "ask whether a seat reservation is needed",
                "recover after missing a stop or exit",
                "verify whether a ticket covers a return trip",
                "ask which exit leads toward a landmark"
            ],
            angles: [
                "a tight transfer time constraint",
                "confirming a boarding or queue rule",
                "clarifying a station or line name",
                "a minor ticket-gate issue",
                "courteous behavior on a crowded train",
                "choosing between two transit options"
            ],
            twists: [
                "rolling a large suitcase during a short transfer",
                "an IC transit card beeped red at the gate",
                "the next train is express and skips small stops",
                "phone battery is low so checking the route verbally",
                "looking for the elevator exit rather than stairs",
                "realizing you boarded the platform for the opposite direction"
            ]
        ),
        "directions": SceneDimensions(
            subSettings: [
                "a busy street intersection",
                "outside a subway or train exit",
                "a public square or plaza",
                "a neighborhood shopping street",
                "near a bridge or riverfront path",
                "inside a large shopping complex",
                "at a tourist information kiosk",
                "outside a museum or park entrance"
            ],
            goals: [
                "ask how far a place is on foot",
                "confirm which way to turn at the next corner",
                "check whether a walkway or shortcut is open",
                "verify you are walking in the right direction",
                "ask for a nearby restroom, ATM, or pharmacy",
                "ask which building entrance to use",
                "confirm a landmark to watch for along the way",
                "ask someone to repeat directions more slowly"
            ],
            angles: [
                "opening with a polite excuse-me",
                "clarifying left, right, or across the street",
                "a practical constraint like carrying luggage",
                "confirming understanding by echoing a landmark",
                "choosing walking versus a short ride",
                "thanking a helpful local naturally"
            ],
            twists: [
                "light rain started so preferring a covered arcade or underground passage",
                "the direct footbridge is temporarily blocked for repair",
                "phone GPS signal drifted between tall buildings",
                "carrying heavy bags so avoiding steep steps",
                "trying to reach the side entrance before dusk",
                "two streets nearby share a confusingly similar name"
            ]
        ),
        "attraction": SceneDimensions(
            subSettings: [
                "a museum ticket desk",
                "a historic site entrance gate",
                "a gallery cloakroom or locker desk",
                "an audio-guide pickup counter",
                "a botanical garden or park gate",
                "a scenic observation deck queue",
                "a local theatre or concert lobby",
                "a cultural center visitor desk"
            ],
            goals: [
                "buy entry tickets for your group",
                "ask whether photography or flash is permitted",
                "check bag-storage or cloakroom rules",
                "request an audio guide or map in a preferred language",
                "ask where a specific exhibition or wing starts",
                "confirm re-entry rules for the same day",
                "ask where to join the timed-entry queue",
                "ask about accessibility, elevators, or seating"
            ],
            angles: [
                "asking permission before taking photos",
                "confirming a quiet-zone or dress etiquette",
                "a timed-slot or group-size detail",
                "clarifying what is included with a pass",
                "politely checking the end of a queue",
                "asking for a brief staff suggestion"
            ],
            twists: [
                "carrying a large backpack that must be stored in a locker",
                "arriving slightly early for a timed entry window",
                "wanting to step out for lunch and re-enter later",
                "checking whether flash photography is banned in one wing",
                "asking for an audio guide in a preferred language",
                "looking for step-free elevator access for a companion"
            ]
        ),
        "hotel": SceneDimensions(
            subSettings: [
                "the hotel front desk at arrival",
                "the luggage storage counter",
                "the breakfast lounge entrance",
                "the concierge or lobby desk",
                "a boutique guesthouse reception",
                "the front desk during checkout",
                "an evening lobby check-in",
                "a ryokan or traditional inn entrance"
            ],
            goals: [
                "check in under a reservation name",
                "leave suitcases before check-in or after checkout",
                "request extra towels, pillows, or a power adapter",
                "ask about Wi-Fi access or room facilities",
                "report a keycard or air-conditioning issue",
                "ask about breakfast location and procedure",
                "request a quieter room or late checkout option",
                "ask staff to call a taxi or explain airport transit"
            ],
            angles: [
                "clarifying local house etiquette (shoes, quiet hours)",
                "a polite follow-up on a small room issue",
                "confirming a booking detail or spelling",
                "an early-morning departure constraint",
                "asking permission to use a shared lounge",
                "thanking reception at checkout"
            ],
            twists: [
                "arriving hours before check-in with two suitcases",
                "the room keycard stopped working after returning from dinner",
                "needing a plug adapter or an extra pillow for the night",
                "leaving early tomorrow morning before breakfast starts",
                "a noisy street outside so checking if a quieter room is free",
                "confirming where to leave the key at early checkout"
            ]
        ),
        "taxi": SceneDimensions(
            subSettings: [
                "a station taxi rank",
                "a hotel driveway pickup",
                "a roadside ride-hail pickup zone",
                "an airport taxi stand",
                "inside a cab nearing the destination",
                "a busy shopping district curb"
            ],
            goals: [
                "state your destination clearly to the driver",
                "confirm whether card or cash payment is accepted",
                "ask to put luggage in the trunk",
                "confirm the exact drop-off side of the street",
                "ask to stop slightly earlier due to traffic",
                "ask for a receipt at the end of the ride",
                "confirm whether a driver matches your pickup",
                "request a slight adjustment to temperature or window"
            ],
            angles: [
                "clarifying a pronunciation or address landmark",
                "carrying bulky luggage politely",
                "a minor pickup location confusion",
                "choosing the safer drop-off corner",
                "checking payment before setting off",
                "a polite arrival and farewell"
            ],
            twists: [
                "heavy traffic ahead so asking to get out at the next safe corner",
                "putting a folding stroller or big suitcase in the trunk",
                "checking whether contactless card works before departing",
                "the hotel entrance is on a one-way side street",
                "needing a paper receipt for travel reimbursement",
                "asking to crack the window or turn down the AC slightly"
            ]
        ),
        "delivery": SceneDimensions(
            subSettings: [
                "a hotel lobby delivery drop-off",
                "a restaurant pickup counter for mobile orders",
                "a phone or intercom check with a courier",
                "a café order-collection window",
                "an apartment entrance gate"
            ],
            goals: [
                "confirm your order number or name at pickup",
                "give clear lobby or entrance drop-off instructions",
                "check whether utensils, sauces, or napkins are included",
                "ask to leave an order with reception",
                "clarify a missing or swapped item politely",
                "ask about an approximate wait at the pickup counter"
            ],
            angles: [
                "verifying an order code or spelling",
                "a minor substitution question",
                "a dietary note or no-cutlery preference",
                "confirming where to meet outside",
                "thanking the courier or counter staff"
            ],
            twists: [
                "the hotel does not allow couriers upstairs so meeting in the lobby",
                "one drink in the mobile pickup order was swapped by mistake",
                "asking for no disposable chopsticks or extra napkins",
                "the courier called because the street entrance is hard to spot",
                "checking which numbered bag matches your pickup code"
            ]
        ),
        "emergency": SceneDimensions(
            subSettings: [
                "a station lost-and-found office",
                "a neighborhood pharmacy counter",
                "a hotel front desk for urgent assistance",
                "a local police box or tourist help desk",
                "a clinic reception desk",
                "a shopping mall security desk"
            ],
            goals: [
                "report a misplaced bag, phone, or transit card",
                "describe an everyday mild symptom at a pharmacy",
                "ask how to reach a nearby clinic or hospital",
                "ask for help contacting a travel companion or hotel",
                "describe where an item was last seen",
                "ask for translation or slow repetition in a stressful moment",
                "ask how to file a basic lost-property report"
            ],
            angles: [
                "staying calm and clear under time pressure",
                "describing an item's color and size precisely",
                "asking someone to speak more slowly",
                "confirming what document or detail is needed next",
                "neutral, practical assistance without medical diagnosis"
            ],
            twists: [
                "a small navy pouch was left on the previous train car",
                "mild motion sickness or a blister needing basic pharmacy supplies",
                "phone has no mobile signal so asking to reach the hotel front desk",
                "needing the station staff to speak more slowly while writing details down",
                "describing a lost umbrella or transit pass by color and time"
            ]
        )
    ]

    private static let fallbackDimensions = SceneDimensions(
        subSettings: [
            "a welcoming neighborhood shop or counter",
            "a local service desk",
            "a busy public venue",
            "a casual community space",
            "a ticket or reception window",
            "a quiet corner venue"
        ],
        goals: [
            "ask for a practical recommendation",
            "clarify an unfamiliar local term",
            "state a clear preference",
            "confirm a quantity or arrangement",
            "resolve a small mix-up politely",
            "request an alternative option",
            "ask what is included",
            "ask for help with the next step",
            "check permission before proceeding",
            "confirm payment or completion"
        ],
        angles: [
            "a practical travel constraint",
            "a choice between two alternatives",
            "polite greeting before a request",
            "clarifying a local custom",
            "politely declining an offer",
            "confirming turn-taking or procedure"
        ],
        twists: [
            "first choice is unavailable so picking a backup",
            "short on time before the next stop",
            "preferring card or mobile payment over cash",
            "asking for a companion as well as yourself",
            "double-checking a small detail to prevent a mix-up",
            "politely declining an unnecessary extra"
        ]
    )

    /// Assigns disjoint micro-scenarios for every scheduled slot, prioritizing
    /// combinations that appear least often in `previousQuestions` and rotating
    /// interactional structure, practical twist, and opening syntax across slots.
    static func plans(
        for slotScenes: [TravelScene],
        kinds: [QuestionKind],
        previousQuestions: [GeneratedQuestion]
    ) -> [SlotScenarioPlan] {
        guard !slotScenes.isEmpty, !kinds.isEmpty else { return [] }
        var historicalKeyCounts: [String: Int] = [:]
        var historicalSubCounts: [String: Int] = [:]
        var historicalGoalCounts: [String: Int] = [:]
        for question in previousQuestions {
            guard let key = question.generation?.diversityKey else { continue }
            historicalKeyCounts[key, default: 0] += 1
            let parts = key.split(separator: "|", omittingEmptySubsequences: false)
            if parts.count >= 3 {
                historicalSubCounts["\(parts[0])|\(parts[1])", default: 0] += 1
                historicalGoalCounts["\(parts[0])|\(parts[2])", default: 0] += 1
            }
        }

        var jobUsedKeys = Set<String>()
        var jobSubCounts: [String: Int] = [:]
        var jobGoalCounts: [String: Int] = [:]
        var jobAngleCounts: [String: Int] = [:]
        var jobInteractionCounts: [String: Int] = [:]
        var jobTwistCounts: [String: Int] = [:]
        var jobOpeningCounts: [String: Int] = [:]

        return slotScenes.enumerated().map { index, scene in
            let kind = kinds[index % kinds.count]
            return pickPlan(
                sceneID: scene.id,
                kind: kind,
                historicalKeyCounts: historicalKeyCounts,
                historicalSubCounts: historicalSubCounts,
                historicalGoalCounts: historicalGoalCounts,
                jobUsedKeys: &jobUsedKeys,
                jobSubCounts: &jobSubCounts,
                jobGoalCounts: &jobGoalCounts,
                jobAngleCounts: &jobAngleCounts,
                jobInteractionCounts: &jobInteractionCounts,
                jobTwistCounts: &jobTwistCounts,
                jobOpeningCounts: &jobOpeningCounts
            )
        }
    }

    /// Produces a fresh, distinct micro-scenario when a slot retries or a
    /// flexible candidate claims an unfilled scene dynamically.
    static func nextPlan(
        for sceneID: String,
        kind: QuestionKind,
        avoidingKeys: Set<String>
    ) -> SlotScenarioPlan {
        let dims = sceneMatrix[sceneID] ?? fallbackDimensions
        var candidates: [(sub: String, goal: String, angle: String, twist: String, key: String)] = []
        let subs = dims.subSettings.shuffled()
        let goals = dims.goals.shuffled()
        let angles = dims.angles.shuffled()
        let twists = dims.twists.shuffled()
        for (i, sub) in subs.enumerated() {
            for (j, goal) in goals.enumerated() {
                let key = "\(sceneID)|\(sub)|\(goal)"
                let angle = angles[(i + j) % angles.count]
                let twist = twists[(i + j) % twists.count]
                candidates.append((sub, goal, angle, twist, key))
            }
        }
        let fresh = candidates.first { !avoidingKeys.contains($0.key) } ?? candidates[0]
        return SlotScenarioPlan(
            sceneID: sceneID,
            subSetting: fresh.sub,
            goal: fresh.goal,
            angle: fresh.angle,
            kind: kind,
            interactionPattern: interactionPatterns.randomElement() ?? interactionPatterns[0],
            twist: fresh.twist,
            openingStyle: openingStyles.randomElement() ?? openingStyles[0]
        )
    }

    /// Picks a shuffled subset of least-cited approved facts for a generation slot so
    /// parallel requests attend to different local details rather than fact #1.
    static func selectFeaturedFacts(
        for request: TrainingRequest,
        previousQuestions: [GeneratedQuestion],
        jobFactCounts: inout [String: Int],
        limit: Int = 3
    ) -> [FeaturedFact] {
        let allFacts = zip(PromptBuilder.factIDs(for: request), PromptBuilder.facts(for: request))
            .map { FeaturedFact(id: $0.0, text: $0.1) }
        guard !allFacts.isEmpty, limit > 0 else { return [] }

        var historyCounts: [String: Int] = [:]
        for question in previousQuestions {
            for id in question.sourceFactIDs ?? [] {
                historyCounts[id, default: 0] += 1
            }
        }

        let shuffled = allFacts.shuffled()
        let sorted = shuffled.sorted { lhs, rhs in
            let lJob = jobFactCounts[lhs.id, default: 0]
            let rJob = jobFactCounts[rhs.id, default: 0]
            if lJob != rJob { return lJob < rJob }
            return historyCounts[lhs.id, default: 0] < historyCounts[rhs.id, default: 0]
        }
        let chosen = Array(sorted.prefix(min(limit, sorted.count)))
        for fact in chosen {
            jobFactCounts[fact.id, default: 0] += 1
        }
        return chosen
    }

    /// Extracts overused opening phrases and overused topic words from recent questions.
    /// Compact negative constraints break stock openers without dumping dozens of raw
    /// prompts that trigger the "pink elephant" attention effect on smaller models.
    static func overusedConstraints(
        from questions: [GeneratedQuestion],
        languageCode: String
    ) -> (openings: [String], keywords: [String]) {
        let window = Array(questions.suffix(40))
        guard !window.isEmpty else { return ([], []) }

        var openingCounts: [String: Int] = [:]
        var openingDisplay: [String: String] = [:]
        var keywordCounts: [String: Int] = [:]
        var keywordDisplay: [String: String] = [:]

        for question in window {
            let texts = question.kind == .spoken
                ? [question.correctAnswer, question.sampleAnswer ?? ""]
                : [question.prompt, question.correctAnswer]

            if let primary = texts.first, let opening = extractOpening(from: primary) {
                let norm = opening.normalized
                if norm.count >= 3 {
                    openingCounts[norm, default: 0] += 1
                    openingDisplay[norm] = openingDisplay[norm] ?? opening.display
                }
            }

            // Count each distinct content token at most once per question so a single
            // multi-option prompt doesn't falsely inflate frequency.
            var seenInQuestion = Set<String>()
            for text in texts where !text.isEmpty {
                for token in extractContentTokens(from: text) {
                    let norm = token.lowercased()
                    guard norm.count >= 2, !stopWords.contains(norm),
                          !norm.allSatisfy(\.isNumber),
                          seenInQuestion.insert(norm).inserted else { continue }
                    keywordCounts[norm, default: 0] += 1
                    keywordDisplay[norm] = keywordDisplay[norm] ?? token
                }
            }
        }

        let openings = openingCounts
            .filter { $0.value >= 2 }
            .sorted { lhs, rhs in lhs.value == rhs.value ? lhs.key < rhs.key : lhs.value > rhs.value }
            .prefix(6)
            .compactMap { openingDisplay[$0.key] }

        let keywords = keywordCounts
            .filter { $0.value >= 3 }
            .sorted { lhs, rhs in lhs.value == rhs.value ? lhs.key < rhs.key : lhs.value > rhs.value }
            .prefix(8)
            .compactMap { keywordDisplay[$0.key] }

        return (Array(openings), Array(keywords))
    }

    static func extractOpening(from text: String) -> (normalized: String, display: String)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let words = extractOrderedTokens(from: trimmed)
        guard !words.isEmpty else { return nil }

        // Spaced scripts (EN/ES/DE/RU/KO): first 2 words form the stock opener ("Excuse me", "Could I").
        if trimmed.contains(" "), words.count >= 2 {
            let display = words.prefix(2).joined(separator: " ")
            let normalized = display.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            return (normalized, display)
        }
        // Unspaced CJK / Japanese: first 3 letters form the stock opener ("すみま", "请问这").
        let letters = trimmed.filter { $0.isLetter }
        guard letters.count >= 3 else { return nil }
        let display = String(letters.prefix(3))
        let normalized = display.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        return (normalized, display)
    }

    private static func extractOrderedTokens(from text: String) -> [String] {
        let tokenizer = NLTokenizer(unit: .word)
        let precomposed = text.precomposedStringWithCanonicalMapping
        tokenizer.string = precomposed
        var tokens: [String] = []
        tokenizer.enumerateTokens(in: precomposed.startIndex..<precomposed.endIndex) { range, _ in
            let token = String(precomposed[range]).filter { $0.isLetter || $0.isNumber }
            if !token.isEmpty { tokens.append(token) }
            return true
        }
        return tokens
    }

    private static func extractContentTokens(from text: String) -> [String] {
        extractOrderedTokens(from: text).filter { token in
            // Require >= 4 chars for ASCII words to skip short particles/pronouns;
            // allow >= 2 chars for CJK/Hangul/Cyrillic content words.
            let isASCII = token.unicodeScalars.allSatisfy(\.isASCII)
            return isASCII ? token.count >= 4 : token.count >= 2
        }
    }

    private static func pickPlan(
        sceneID: String,
        kind: QuestionKind,
        historicalKeyCounts: [String: Int],
        historicalSubCounts: [String: Int],
        historicalGoalCounts: [String: Int],
        jobUsedKeys: inout Set<String>,
        jobSubCounts: inout [String: Int],
        jobGoalCounts: inout [String: Int],
        jobAngleCounts: inout [String: Int],
        jobInteractionCounts: inout [String: Int],
        jobTwistCounts: inout [String: Int],
        jobOpeningCounts: inout [String: Int]
    ) -> SlotScenarioPlan {
        let dims = sceneMatrix[sceneID] ?? fallbackDimensions
        let subs = dims.subSettings.shuffled()
        let goals = dims.goals.shuffled()
        let angles = dims.angles.shuffled()
        let interactions = interactionPatterns.shuffled()
        let twists = dims.twists.shuffled()
        let openings = openingStyles.shuffled()

        // Pick least-used subSetting in this job, breaking ties by history.
        let sub = subs.min { lhs, rhs in
            let lJob = jobSubCounts["\(sceneID)|\(lhs)", default: 0]
            let rJob = jobSubCounts["\(sceneID)|\(rhs)", default: 0]
            if lJob != rJob { return lJob < rJob }
            return historicalSubCounts["\(sceneID)|\(lhs)", default: 0] < historicalSubCounts["\(sceneID)|\(rhs)", default: 0]
        } ?? dims.subSettings[0]

        // Pick least-used goal in this job, strongly preferring unused (sub, goal) pair.
        let goal = goals.min { lhs, rhs in
            let lKey = "\(sceneID)|\(sub)|\(lhs)"
            let rKey = "\(sceneID)|\(sub)|\(rhs)"
            let lUsed = jobUsedKeys.contains(lKey) ? 1 : 0
            let rUsed = jobUsedKeys.contains(rKey) ? 1 : 0
            if lUsed != rUsed { return lUsed < rUsed }
            let lJob = jobGoalCounts["\(sceneID)|\(lhs)", default: 0]
            let rJob = jobGoalCounts["\(sceneID)|\(rhs)", default: 0]
            if lJob != rJob { return lJob < rJob }
            let lHistKey = historicalKeyCounts[lKey, default: 0]
            let rHistKey = historicalKeyCounts[rKey, default: 0]
            if lHistKey != rHistKey { return lHistKey < rHistKey }
            return historicalGoalCounts["\(sceneID)|\(lhs)", default: 0] < historicalGoalCounts["\(sceneID)|\(rhs)", default: 0]
        } ?? dims.goals[0]

        let angle = angles.min { lhs, rhs in
            jobAngleCounts["\(sceneID)|\(lhs)", default: 0] < jobAngleCounts["\(sceneID)|\(rhs)", default: 0]
        } ?? dims.angles[0]

        let interaction = interactions.min { lhs, rhs in
            jobInteractionCounts[lhs, default: 0] < jobInteractionCounts[rhs, default: 0]
        } ?? interactionPatterns[0]

        let twist = twists.min { lhs, rhs in
            jobTwistCounts["\(sceneID)|\(lhs)", default: 0] < jobTwistCounts["\(sceneID)|\(rhs)", default: 0]
        } ?? dims.twists[0]

        let opening = openings.min { lhs, rhs in
            jobOpeningCounts[lhs, default: 0] < jobOpeningCounts[rhs, default: 0]
        } ?? openingStyles[0]

        let plan = SlotScenarioPlan(
            sceneID: sceneID,
            subSetting: sub,
            goal: goal,
            angle: angle,
            kind: kind,
            interactionPattern: interaction,
            twist: twist,
            openingStyle: opening
        )
        jobUsedKeys.insert(plan.diversityKey)
        jobSubCounts["\(sceneID)|\(sub)", default: 0] += 1
        jobGoalCounts["\(sceneID)|\(goal)", default: 0] += 1
        jobAngleCounts["\(sceneID)|\(angle)", default: 0] += 1
        jobInteractionCounts[interaction, default: 0] += 1
        jobTwistCounts["\(sceneID)|\(twist)", default: 0] += 1
        jobOpeningCounts[opening, default: 0] += 1
        return plan
    }
}
