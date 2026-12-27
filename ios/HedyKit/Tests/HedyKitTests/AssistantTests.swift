import Foundation
import Testing
@testable import HedyKit

private func message(_ json: String) throws -> AssistantMessage {
    try #require(JSON.decode(Data(json.utf8)).flatMap(AssistantMessage.init))
}

@Suite struct AssistantPartsTests {
    private let long: JSON = ["t": "ai.job", "job": "a", "phase": "ready", "request": .string(String(repeating: "予約🍣", count: 3000))]

    @Test func shortMessageStaysWhole() {
        let m: JSON = ["t": "ai.sync"]
        #expect(AssistantParts.split(m) == [m])
    }

    @Test func roundTripInAnyOrder() throws {
        let parts = AssistantParts.split(long)
        #expect(parts.count > 2)
        #expect(parts.allSatisfy { $0.encoded().count < AssistantParts.longest })
        for order in [parts, parts.reversed(), parts.shuffled()] {
            var pile = AssistantParts()
            for p in order.dropLast() { #expect(pile.add(p) == nil) }
            #expect(pile.add(order[order.count - 1]) == long)
        }
    }

    @Test func interleavedMessages() throws {
        let other: JSON = ["t": "ai.jobs", "items": .array(Array(repeating: ["request": .string(String(repeating: "x", count: 1000))], count: 20))]
        let a = AssistantParts.split(long), b = AssistantParts.split(other)
        var pile = AssistantParts(), whole: [JSON] = []
        for i in 0..<max(a.count, b.count) {
            for p in [a, b] where i < p.count {
                if let m = pile.add(p[i]) { whole.append(m) }
            }
        }
        #expect(whole.count == 2 && whole.contains(long) && whole.contains(other))
    }

    @Test func repeatedPartCountsOnce() throws {
        let parts = AssistantParts.split(long)
        var pile = AssistantParts()
        #expect(pile.add(parts[0]) == nil && pile.add(parts[0]) == nil)
        var last: JSON?
        for p in parts.dropFirst() { last = pile.add(p) }
        #expect(last == long)
    }

    @Test(arguments: [
        #"{"t":"ai.part","id":"a","n":2,"of":2,"data":""}"#, #"{"t":"ai.part","id":"a","n":-1,"of":2,"data":""}"#,
        #"{"t":"ai.part","id":"a","n":0,"of":0,"data":""}"#, #"{"t":"ai.part","id":"a","n":0,"of":1e300,"data":""}"#,
        #"{"t":"ai.part","id":"a","n":0.5,"of":2,"data":""}"#, #"{"t":"ai.part","id":"a","of":1,"data":"e30"}"#,
        #"{"t":"ai.part","id":"a","n":0,"of":1,"data":"?!"}"#,
    ])
    func nonsenseIsIgnored(_ json: String) throws {
        var pile = AssistantParts()
        let part = try #require(JSON.decode(Data(json.utf8)))
        #expect(pile.add(part) == nil)
    }

    @Test func unfinishedMessagesAreGivenUp() {
        var pile = AssistantParts()
        func part(_ id: String, _ n: Int) -> JSON { ["t": "ai.part", "id": .string(id), "n": .number(Double(n)), "of": 2, "data": .string(Data((n == 0 ? "{" : "}").utf8).base64URL)] }
        for i in 0...AssistantParts.mostMessages { _ = pile.add(part("\(i)", 0)) }
        #expect(pile.add(part("0", 1)) == nil)
        #expect(pile.add(part("1", 1)) == nil) // the late part of 0 took the place of 1
        #expect(pile.add(part("8", 1)) == JSON.object([:]))
    }
}

@Suite struct AssistantMessageTests {
    @Test func wholeJob() throws {
        guard case .job(let job) = try message(#"""
        {"t":"ai.job","job":"0F5C2A6E-0000-4000-8000-000000000001","at":1798160400,"request":"订位","rehearsal":false,"phase":"calling","new_member":{"x":[1]},
         "brief":{"callee":"居酒屋 さくら亭","number":"0300000000","number_source":"https://example.com/","language":"Japanese","objective":"o","ask":["a"],
                  "facts":["f"],"limits":["l"],"background":["b"],"opening":"お世話になります","scene":"new",
                  "owner_questions":[{"question":"q","why":"w","suggestions":["1","2"],"required":true,"lasting":false}],
                  "likely_questions":[{"question":"lq","answer":""}]},
         "consent":[{"label":"住址","value":"v"}],"warning":"w","line":"connected","who":"person","since":1798160460,
         "question":{"id":2,"question":"吸烟席？","suggestions":["好","不要"],"locked":"","until":1798160550},
         "notes":[{"kind":"steer","text":"s","at":1798160470,"by":"owner"},{"kind":"keys","text":"1","at":1798160471,"by":"assistant"},{"kind":"wave","text":"later version","at":1}]}
        """#) else { return #expect(Bool(false)) }
        #expect(job.id == "0f5c2a6e-0000-4000-8000-000000000001")
        #expect(job.phase == .calling && job.line == .connected && job.who == .person)
        #expect(job.brief?.ownerQuestions == [.init(question: "q", why: "w", suggestions: ["1", "2"], required: true, lasting: false)])
        #expect(job.brief?.likelyQuestions.first?.answer == "")
        #expect(job.consent == [.init(label: "住址", value: "v")])
        #expect(job.question?.id == 2 && job.question?.until == Date(timeIntervalSince1970: 1_798_160_550))
        #expect(job.notes.map(\.kind) == [.steer, .keys] && job.notes.map(\.byAssistant) == [false, true])
        #expect(job.result == nil && job.outcome == nil)
    }

    @Test func optionalMembersMayBeMissing() throws {
        guard case .job(let job) = try message(#"{"t":"ai.job","job":"a","phase":"planning"}"#) else { return #expect(Bool(false)) }
        #expect(job.brief == nil && job.question == nil && job.since == nil && job.consent.isEmpty && job.error.isEmpty && !job.rehearsal)
        guard case .job(let empty) = try message(#"{"t":"ai.job","job":"a","phase":"done","brief":{},"question":null,"outcome":{},"result":{"reason":"busy"}}"#) else { return #expect(Bool(false)) }
        #expect(empty.brief?.callee == "" && empty.brief?.ownerQuestions == [] && empty.question == nil)
        #expect(empty.outcome?.status == nil && empty.result == .init(reason: "busy", seconds: 0, unconfirmed: false))
        guard case .job(let waiting) = try message(#"{"t":"ai.job","job":"a","phase":"calling","line":"waiting","tries":3,"next":1000,"why":"busy"}"#) else { return #expect(Bool(false)) }
        guard case .job(let taken) = try message(#"{"t":"ai.job","job":"a","phase":"calling","line":"connected","handover":{"state":"ringing","from":"701","by":"callee","cue":[{"say":"はい","read":"","means":"是"},{"read":"x"}]}}"#) else { return #expect(Bool(false)) }
        #expect(taken.handover?.state == .ringing && taken.handover?.from == "701" && taken.handover?.byCallee == true && waiting.handover == nil)
        #expect(taken.listen.isEmpty && !taken.listening)
        #expect(taken.handover?.cue == [.init(say: "はい", read: "", means: "是")])
        guard case .lines(_, let lines) = try message(#"{"t":"ai.lines","job":"a","items":[{"id":1,"side":"owner","text":"x"},{"id":2,"side":"?","text":"y"}]}"#) else { return #expect(Bool(false)) }
        #expect(lines.map(\.side) == [.owner])
        #expect(waiting.line == .waiting && waiting.tries == 3 && waiting.next == Date(timeIntervalSince1970: 1000) && waiting.why == "busy" && !waiting.again)
        guard case .job(let again) = try message(#"{"t":"ai.job","job":"a","phase":"done","brief":{},"again":true,"outcome":{"summary":"x"}}"#) else { return #expect(Bool(false)) }
        #expect(again.canBePlaced(after: AssistantTranscript()) && again.tries == 1)
        guard case .job(let open) = try message(#"{"t":"ai.job","job":"a","phase":"done","result":{"reason":"owner","seconds":9,"unconfirmed":true}}"#) else { return #expect(Bool(false)) }
        #expect(open.result?.unconfirmed == true)
        guard case .profile(let me) = try message(#"{"t":"ai.me"}"#) else { return #expect(Bool(false)) }
        #expect(me.items.isEmpty && me.voices.isEmpty && me.phoneWorks)
    }

    @Test func review() throws {
        guard case .job(let job) = try message(#"""
        {"t":"ai.job","job":"a","phase":"done","outcome":{"status":"done"},
         "review":{"good":["短い"],"bad":["確認が多い","確認が多い"],"seconds":112.4,"share":61,"after":9}}
        """#) else { return #expect(Bool(false)) }
        #expect(job.review?.good == ["短い"] && job.review?.bad == ["確認が多い"])
        #expect(job.review?.seconds == 112.4 && job.review?.share == 61 && job.review?.after == 9)
        guard case .job(let none) = try message(#"{"t":"ai.job","job":"a","phase":"done","review":null}"#) else { return #expect(Bool(false)) }
        #expect(none.review == nil)
        guard case .job(let odd) = try message(#"{"t":"ai.job","job":"a","phase":"done","review":{"share":1e300}}"#) else { return #expect(Bool(false)) }
        #expect(odd.review?.share == nil && odd.review?.after == nil && odd.review?.seconds == 0 && odd.review?.good == [])
    }

    @Test func lessons() throws {
        guard case .profile(let me) = try message(#"""
        {"t":"ai.me","name":"田中","lessons":[{"id":"1","text":"说完就挂","used":true,"by":"owner"},
         {"id":"2","text":"先报来意","used":false,"by":"calls","callee":"居酒屋 さくら亭"},{"id":"3","used":true}]}
        """#) else { return #expect(Bool(false)) }
        #expect(me.lessons?.map(\.id) == ["1", "2"])
        #expect(me.lessons?.map(\.isUsed) == [true, false] && me.lessons?.map(\.fromOwner) == [true, false])
        #expect(me.lessons?.map(\.callee) == [nil, "居酒屋 さくら亭"])
        guard case .profile(let new) = try message(#"{"t":"ai.me","lessons":[]}"#) else { return #expect(Bool(false)) }
        #expect(new.lessons == []) // it learns, but knows nothing yet
        guard case .profile(let old) = try message(#"{"t":"ai.me","name":"田中"}"#) else { return #expect(Bool(false)) }
        #expect(old.lessons == nil)
    }

    @Test func whatTheOwnerSaysAboutTheTalk() throws {
        #expect(AssistantRequest.feedback(job: "a", "简短一点") == JSON.decode(Data(#"{"t":"ai.feedback","job":"a","text":"简短一点"}"#.utf8)))
        #expect(AssistantRequest.unlearn("7") == JSON.decode(Data(#"{"t":"ai.unlearn","id":"7"}"#.utf8)))
    }

    @Test func unusableMessagesAreIgnored() {
        for json in [#"{"t":"ai.new-thing"}"#, #"{"t":"ai.job","phase":"ready"}"#, #"{"t":"ai.job","job":"a","phase":"resting"}"#,
                     #"{"t":"ai.partial","job":"a","side":"nobody","text":"x"}"#, #"{"t":"ai.changes"}"#] {
            #expect(JSON.decode(Data(json.utf8)).flatMap(AssistantMessage.init) == nil)
        }
    }

    @Test func gatewayState() throws {
        func agent(_ json: String) throws -> Bool? {
            guard case .state(let s)? = JSON.decode(Data(json.utf8)).flatMap(GatewayClient.event) else { throw HedyCryptoError.badHello }
            return s.agent
        }
        #expect(try agent(#"{"t":"state","gateway":"Home","line":{"registered":true},"version":"1"}"#) == nil)
        #expect(try agent(#"{"t":"state","gateway":"Home","line":{"registered":true},"agent":false}"#) == false)
        #expect(try agent(#"{"t":"state","gateway":"Home","line":{"registered":true},"agent":true}"#) == true)
        guard case .assistant(.offline)? = GatewayClient.event(["t": "ai.offline"]) else { return #expect(Bool(false)) }
    }

    @Test func push() throws {
        let psk = randomBytes(32), device = randomBytes(16)
        let pairing = try Pairing(uri: "hedy://pair?v=1&gw=\(randomBytes(16).base64URL)&name=Home&device=\(device.base64URL)&psk=\(psk.base64URL)&direct=192.0.2.1:7788")
        func push(_ json: String) -> AssistantPush? {
            AssistantPush(userInfo: ["h": PushBox.seal(Data(json.utf8), psk: psk, deviceID: device).base64URL], pairing: pairing)
        }
        let q = push(#"{"t":"ai","id":"A1","title":"さくら亭","body":"吸烟席？","kind":"question","question":3,"time":1}"#)
        #expect(q?.job == "a1" && q?.isQuestion == true && q?.question == 3 && q?.body == "吸烟席？")
        #expect(push(#"{"t":"ai","id":"A1","title":"x","body":"busy","kind":"result"}"#)?.question == nil)
        #expect(push(#"{"t":"msg","id":"A1","from":"1","body":"x"}"#) == nil)
        #expect(AssistantPush(userInfo: ["h": "AAAA"], pairing: pairing) == nil)
    }

    @Test func endings() {
        #expect(AssistantEnding(reason: "no-answer") == .noAnswer)
        #expect(AssistantEnding(reason: "closed") == .closed)
        #expect(AssistantEnding(reason: "failed: 401 Unauthorized") == .failed)
        #expect(AssistantEnding(reason: "failed (no common codec)") == .failed)
        #expect(AssistantEnding(reason: "model unavailable: timeout") == .modelUnavailable)
        #expect(AssistantEnding(reason: "unconfirmed") == .unconfirmed)
        #expect(AssistantEnding(reason: "abducted") == .other)
        #expect(AssistantEnding.details("failed: 401 Unauthorized") == "401 Unauthorized")
        #expect(AssistantEnding.details("failed (no common codec)") == "no common codec")
        #expect(AssistantEnding.details("busy") == nil)
        for code in ["busy", "model-lost", "unconfirmed", "failed: x y", "model unavailable: x", "new-code", ""] { #expect(AssistantEnding.isCode(code)) }
        for summary in ["已订好 12 月 26 日晚上 8 点，4 位。", "The table is booked.", "予約できました。"] { #expect(!AssistantEnding.isCode(summary)) }
    }
}

@Suite struct AssistantTranscriptTests {
    private func lines(_ items: String, job: String = "a") throws -> AssistantMessage {
        try message(#"{"t":"ai.lines","job":"\#(job)","items":[\#(items)]}"#)
    }

    @Test func linesAreReplacedByID() throws {
        var t = AssistantTranscripts()
        t.apply(try lines(#"{"id":1,"side":"callee","text":"はい","at":0.5},{"id":3,"side":"callee","text":"何時","at":6}"#))
        t.apply(try lines(#"{"id":2,"side":"assistant","text":"もしもし","at":2}"#))
        t.apply(try lines(#"{"id":1,"side":"callee","text":"はい","translation":"喂","at":0.5}"#))
        #expect(t["a"].lines.map(\.id) == [1, 2, 3])
        #expect(t["a"].lines.map(\.translation) == ["喂", "", ""])
        #expect(t["b"].lines.isEmpty)
    }

    @Test func lineEndsThePartialOfItsSide() throws {
        var t = AssistantTranscripts()
        t.apply(try message(#"{"t":"ai.partial","job":"a","side":"callee","text":"何名"}"#))
        t.apply(try message(#"{"t":"ai.partial","job":"a","side":"assistant","text":"4"}"#))
        t.apply(try lines(#"{"id":1,"side":"callee","text":"何名様ですか","at":1}"#))
        #expect(t["a"].partial(.callee) == nil && t["a"].partial(.assistant) == "4")
        // The translation of an old line leaves alone what is being said now.
        t.apply(try message(#"{"t":"ai.partial","job":"a","side":"callee","text":"お席は"}"#))
        t.apply(try lines(#"{"id":1,"side":"callee","text":"何名様ですか","translation":"几位？","at":1}"#))
        #expect(t["a"].partial(.callee) == "お席は")
        t.apply(try message(#"{"t":"ai.job","job":"a","phase":"summing"}"#))
        #expect(t["a"].partial(.callee) == nil && t["a"].lines.count == 1)
    }

    @Test(arguments: ["calling", "planning", "ready"])
    func usingAFinishedCallAgainStartsEmpty(_ next: String) throws {
        var t = AssistantTranscripts()
        t.apply(try message(#"{"t":"ai.job","job":"a","phase":"calling"}"#))
        t.apply(try lines(#"{"id":1,"side":"callee","text":"x","at":1},{"id":2,"side":"callee","text":"y","at":2}"#))
        t.apply(try message(#"{"t":"ai.job","job":"a","phase":"calling","who":"person"}"#))
        #expect(t["a"].lines.count == 2)
        t.apply(try message(#"{"t":"ai.job","job":"a","phase":"summing"}"#))
        t.apply(try message(#"{"t":"ai.job","job":"a","phase":"done"}"#))
        #expect(t["a"].lines.count == 2)
        t.apply(try message(#"{"t":"ai.job","job":"a","phase":"\#(next)"}"#))
        #expect(t["a"].lines.isEmpty)
    }

    /// The whole second call happened while the app was away.
    @Test func linesOfTwoCallsAreNotMixed() throws {
        var t = AssistantTranscripts()
        t.apply(try message(#"{"t":"ai.job","job":"a","phase":"done","since":100}"#))
        t.apply(try lines(#"{"id":1,"side":"callee","text":"old","at":1},{"id":2,"side":"callee","text":"old","at":2}"#))
        t.apply(try message(#"{"t":"ai.job","job":"a","phase":"done","since":100}"#))
        #expect(t["a"].lines.count == 2)
        t.apply(try message(#"{"t":"ai.job","job":"a","phase":"done","since":200}"#))
        t.apply(try lines(#"{"id":1,"side":"callee","text":"new","at":1}"#))
        #expect(t["a"].lines.map(\.text) == ["new"])
    }

    @Test func notesStandWhereTheyWereSent() throws {
        var t = AssistantTranscripts()
        t.apply(try lines(#"{"id":1,"side":"callee","text":"x","at":1},{"id":2,"side":"callee","text":"y","at":10}"#))
        guard case .job(let job) = try message(#"""
        {"t":"ai.job","job":"a","phase":"calling","since":1000,"notes":[{"kind":"steer","text":"before","at":990},{"kind":"say","text":"between","at":1005},{"kind":"bye","text":"","at":1020}]}
        """#) else { return #expect(Bool(false)) }
        #expect(t["a"].entries(notes: job.notes, since: job.since).map(\.id) == ["note-0", "line-1", "note-1", "line-2", "note-2"])
        #expect(t["a"].entries(notes: [], since: nil).map(\.id) == ["line-1", "line-2"])
    }
}

@Suite struct AssistantStateTests {
    @Test func jobRefreshesTheList() throws {
        var s = AssistantState()
        s.apply(try message(#"{"t":"ai.job","job":"a","at":20,"phase":"planning"}"#))
        #expect(s.rows == nil) // not known yet, rather than empty
        s.apply(try message(#"{"t":"ai.jobs","items":[{"job":"b","at":30,"phase":"done","status":"done"},{"job":"c","at":10,"phase":"done","status":"odd"},{"job":"d","phase":"odd"}]}"#))
        #expect(s.rows?.map(\.id) == ["b", "c"] && s.rows?.last?.status == nil)
        s.apply(try message(#"{"t":"ai.job","job":"a","at":20,"phase":"ready","brief":{"callee":"さくら亭"}}"#))
        #expect(s.rows?.map(\.id) == ["b", "a", "c"] && s.rows?[1].callee == "さくら亭")
        s.apply(try message(#"{"t":"ai.job","job":"a","at":20,"phase":"calling"}"#))
        #expect(s.live?.id == "a" && s.rows?[1].phase == .calling && s.rows?.count == 3)
        s.remove("a")
        #expect(s.live == nil && s.rows?.map(\.id) == ["b", "c"])
    }

    @Test func callThatEndedWhileAwayIsNotLive() throws {
        var s = AssistantState()
        s.apply(try message(#"{"t":"ai.job","job":"a","at":20,"phase":"calling"}"#))
        s.apply(try message(#"{"t":"ai.job","job":"b","at":10,"phase":"done"}"#))
        s.apply(try message(#"{"t":"ai.jobs","items":[{"job":"a","at":20,"phase":"done"},{"job":"b","at":10,"phase":"done"}]}"#))
        #expect(s.live == nil && s.jobs["a"] == nil && s.jobs["b"] != nil)
    }

    @Test func callDeletedElsewhereIsNotLive() throws {
        var s = AssistantState()
        s.apply(try message(#"{"t":"ai.job","job":"a","at":20,"phase":"calling"}"#))
        s.apply(try message(#"{"t":"ai.job","job":"b","at":10,"phase":"done"}"#))
        s.apply(try message(#"{"t":"ai.jobs","items":[]}"#))
        #expect(s.live == nil && s.jobs["b"] != nil) // an old one may just not be listed
    }

    @Test func receipts() throws {
        #expect(try message(#"{"t":"ai.ok","ref":"r"}"#) == .ok(ref: "r"))
        #expect(try message(#"{"t":"ai.error","job":"A","ref":"r","message":"m"}"#) == .error(job: "a", ref: "r", message: "m"))
        #expect(try message(#"{"t":"ai.error","message":"m"}"#) == .error(job: nil, ref: nil, message: "m"))
    }

    @Test(arguments: [
        (#""phase":"ready""#, true), (#""phase":"planning""#, false), (#""phase":"calling""#, false),
        (#""phase":"done","result":{"reason":"busy"}"#, true), (#""phase":"done","outcome":{"status":"done"}"#, false),
        (#""phase":"done","rehearsal":true,"outcome":{"status":"done"}"#, true),
    ])
    func whenACallCanBePlaced(_ members: String, _ can: Bool) throws {
        guard case .job(let job) = try message(#"{"t":"ai.job","job":"a","brief":{"number":"0300000000"},\#(members)}"#) else { return #expect(Bool(false)) }
        #expect(job.canBePlaced(after: AssistantTranscript()) == can)
        var talked = AssistantTranscripts()
        talked.apply(try message(#"{"t":"ai.lines","job":"a","items":[{"id":1,"side":"callee","text":"はい","at":1}]}"#))
        #expect(job.canBePlaced(after: talked["a"]) == (can && (job.phase == .ready || job.rehearsal)))
    }

    @Test(arguments: [
        (#""phase":"done","outcome":{"status":"done"}"#, true), (#""phase":"done","again":true,"outcome":{"status":"partly"}"#, true),
        (#""phase":"done","rehearsal":true,"outcome":{"status":"done"}"#, false), (#""phase":"summing""#, false), (#""phase":"calling""#, false),
    ])
    func whenTheTalkCanBeJudged(_ members: String, _ can: Bool) throws {
        guard case .job(let job) = try message(#"{"t":"ai.job","job":"a",\#(members)}"#) else { return #expect(Bool(false)) }
        var talk = AssistantTranscripts()
        talk.apply(try message(#"{"t":"ai.lines","job":"a","items":[{"id":1,"side":"callee","text":"はい","at":1}]}"#))
        #expect(!job.canBeJudged(after: talk["a"])) // the assistant has said nothing
        talk.apply(try message(#"{"t":"ai.lines","job":"a","items":[{"id":2,"side":"assistant","text":"予約を","at":2}]}"#))
        #expect(job.canBeJudged(after: talk["a"]) == can)
    }

    @Test func aReviewedTalkCanBeJudgedBeforeItsLinesAreThere() throws {
        guard case .job(let job) = try message(#"{"t":"ai.job","job":"a","phase":"done","review":{"bad":["x"]}}"#) else { return #expect(Bool(false)) }
        #expect(job.canBeJudged(after: AssistantTranscript()))
    }

    @Test func changesWaitUntilSettled() throws {
        var s = AssistantState()
        s.apply(try message(#"{"t":"ai.changes","id":"1","items":[{"label":"过敏","new":"虾"}],"forget":[],"refused":["密码"]}"#))
        s.apply(try message(#"{"t":"ai.changes","id":"2","refused":["密码"]}"#))
        s.apply(try message(#"{"t":"ai.changes","id":"1","items":[{"label":"过敏","old":"虾","new":"虾、蟹","ask_first":true}]}"#))
        #expect(s.changes.map(\.id) == ["1", "2"])
        #expect(s.changes[0].items == [.init(label: "过敏", old: "虾", new: "虾、蟹", askFirst: true)])
        #expect(s.changes[0].proposesAnything && !s.changes[1].proposesAnything)
        s.settle("1")
        #expect(s.changes.map(\.id) == ["2"])
    }
}
