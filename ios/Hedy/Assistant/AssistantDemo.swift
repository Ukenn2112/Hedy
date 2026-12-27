#if DEBUG
import Foundation
import HedyKit
import UserNotifications

/// Development: a made-up assistant, to look at its screens without a gateway.
/// Launch with `-AssistantDemo <stage>`; the stages are the cases of `Stage`.
/// Its messages go through the same decoding as real ones, and it answers what
/// the app sends, so the whole way from a request to the summary can be walked.
/// All people, places and numbers are invented.
@MainActor
final class AssistantDemo {
    enum Stage: String {
        case empty, list, changes, planning, ready, moving, noNumber = "no-number", ringing, waiting, choice, calling, question, locked, handover, talking, listening
        case summing, done, partly, rehearsed, unconfirmed, busy, failed, gone, me, voices, offline, bar
    }

    static let stage = UserDefaults.standard.string(forKey: "AssistantDemo")
    static let pairing = try? Pairing(uri: "hedy://pair?v=1&gw=\(Data(count: 16).base64URL)&name=Home&device=\(Data(count: 16).base64URL)&psk=\(Data(count: 32).base64URL)&direct=192.0.2.1:7788")

    private unowned let model: AppModel
    private let id = "00000000-0000-4000-8000-000000000001"
    private var job: [String: JSON] = [:]
    private var others: [JSON]
    private var me: [String: JSON]
    private var script: Task<Void, Never>?

    init(model: AppModel, stage: String) {
        self.model = model
        others = Self.earlier
        me = Self.profile
        let stage = Stage(rawValue: stage) ?? .list
        Task { start(stage) }
    }

    private func start(_ stage: Stage) {
        model.openTab = "assistant"
        model.assistant.gatewayReported(agent: true)
        begin(id: id, request: "帮我订 12 月 26 日周六晚上 8 点，4 个人，居酒屋さくら亭，最好有包间")
        var opens = true
        switch stage {
        case .empty: others = []; job = [:]; opens = false
        case .list: phase("ready", Self.plan); opens = false
        case .changes: job = [:]; opens = false; send(Self.changes)
        case .planning: break
        case .ready: phase("ready", Self.plan)
        case .moving: // the items change while the owner looks at the plan
            phase("ready", Self.plan)
            run { [self] in
                try await Task.sleep(for: .seconds(15))
                job["consent"] = [["label": "住址", "value": "东京都千代田区 1-1-1"], ["label": "生日", "value": "1 月 1 日"]]
                publish()
            }
        case .noNumber: phase("ready", Self.plan); setBrief("number", ""); setBrief("number_source", "")
        case .ringing: phase("calling", Self.plan); job["line"] = "ringing"
        case .waiting:
            call(asking: nil)
            job.merge(["line": "waiting", "who": "announcement", "tries": 3, "why": "线路繁忙，录音请稍后再打", "next": .number(Date.now.timeIntervalSince1970.rounded() + 75)]) { $1 }
        case .choice:
            call(asking: ["id": 3, "question": "线路繁忙，录音请稍后再打。要一直重拨，直到打通吗？", "suggestions": ["一直打，直到打通", "不打了"], "locked": "",
                          "until": .number(Date.now.timeIntervalSince1970 + 590)])
            job.merge(["line": "waiting", "who": "announcement", "why": "线路繁忙，录音请稍后再打"]) { $1 }
        case .calling: call(asking: nil)
        case .handover: call(asking: nil); handOver("ringing")
        case .talking: call(asking: nil); handOver("talking")
        case .listening: call(asking: nil); job["listening"] = true
        case .question: call(asking: Self.question)
        case .locked: call(asking: Self.lockedQuestion)
        case .bar:
            call(asking: Self.question)
            opens = false
            model.openTab = "keypad"
            // To try the notifications with `simctl push`.
            Task { try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) }
        case .summing: call(asking: nil); finish(summary: false)
        case .done: call(asking: nil); finish(summary: true)
        case .partly: // it can be called again
            call(asking: nil)
            finish(summary: true)
            job["again"] = true
            job["outcome"] = .object((Self.outcome.object ?? [:]).merging(["status": "partly"]) { $1 })
        case .rehearsed: call(asking: nil); job["rehearsal"] = true; finish(summary: true)
        case .unconfirmed:
            call(asking: nil)
            finish(summary: true)
            job["result"] = ["reason": "owner", "seconds": 134, "unconfirmed": true]
        case .busy: phase("done", Self.plan); job["result"] = ["reason": "busy", "seconds": 0]
        case .failed: job["phase"] = "failed"; job["error"] = "The preparation failed: the search service did not answer."
        case .gone: job = [:]
        case .me: job = [:]; opens = false; model.preview = "assistant-me"
        case .voices: job = [:]; opens = false; model.preview = "assistant-voices"
        case .offline: job = [:]; opens = false
        }
        publish()
        if opens { model.openJob = id }
        if stage == .offline { model.assistant.gatewayReported(agent: false) }
        if stage == .calling { talk() }
    }

    // MARK: To the app

    private func send(_ m: JSON) {
        // Through the wire format, parts included.
        var parts = AssistantParts()
        for part in AssistantParts.split(m) {
            let whole = part["t"]?.string == "ai.part" ? parts.add(part) : part
            if let whole, let message = AssistantMessage(whole) { model.assistant.handle(message) }
        }
    }

    private func publish() {
        send(.object(me))
        if !job.isEmpty { send(.object(job)) }
        let mine: [JSON] = job.isEmpty ? [] : [[
            "job": job["job"] ?? "", "at": job["at"] ?? 0, "phase": job["phase"] ?? "", "callee": job["brief"]?["callee"] ?? "",
            "number": job["brief"]?["number"] ?? "", "request": job["request"] ?? "", "status": job["outcome"]?["status"] ?? "",
            "summary": job["outcome"]?["summary"] ?? "", "rehearsal": job["rehearsal"] ?? false,
            "reason": job["result"]?["reason"] ?? "",
        ]]
        send(["t": "ai.jobs", "items": .array(mine + others)])
    }

    private func begin(id: String, request: String) {
        job = ["t": "ai.job", "job": .string(id), "at": .number(Date.now.timeIntervalSince1970.rounded() - 60), "request": .string(request),
               "rehearsal": false, "phase": "planning"]
    }

    private func phase(_ phase: String, _ members: [String: JSON] = [:]) {
        job["phase"] = .string(phase)
        job.merge(members) { $1 }
    }

    private func setBrief(_ key: String, _ value: JSON) {
        guard var brief = job["brief"]?.object else { return }
        brief[key] = value
        job["brief"] = .object(brief)
    }

    private func call(asking question: JSON?) {
        let since = Date.now.timeIntervalSince1970.rounded() - 48
        phase("calling", Self.plan)
        job.merge(["line": "connected", "who": "person", "since": .number(since), "listen": "701", "listening": false,
                   "notes": [["kind": "keys", "text": "1", "at": .number(since - 2), "by": "assistant"],
                             ["kind": "steer", "text": "如果没有包间，靠窗的位子也行", "at": .number(since + 25), "by": "owner"]]]) { $1 }
        job["question"] = question
        send(.object(job))
        send(["t": "ai.lines", "job": job["job"] ?? "", "items": .array(Self.lines)])
        if question == nil {
            send(["t": "ai.partial", "job": job["job"] ?? "", "side": "callee", "text": "ただいま個室の空きを確認"])
        }
    }

    /// The conversation goes on until a question needs the owner.
    private func talk() {
        run { [self] in
            for text in ["ただいま個室の空きを確認いたしますので", "ただいま個室の空きを確認いたしますので、少々お待ちください"] {
                try await Task.sleep(for: .seconds(1.5))
                send(["t": "ai.partial", "job": job["job"] ?? "", "side": "callee", "text": .string(text)])
            }
            try await Task.sleep(for: .seconds(1))
            line(6, "callee", "ただいま個室の空きを確認いたしますので、少々お待ちください。", "我确认一下包间是否有空，请稍等。")
            try await Task.sleep(for: .seconds(4))
            line(7, "callee", "お待たせしました。個室は喫煙席のみのご案内になりますが、よろしいでしょうか。", "让您久等了。包间只有吸烟席，可以吗？")
            try await Task.sleep(for: .seconds(1))
            job["question"] = Self.question
            publish()
        }
    }

    private func handOver(_ state: String?) {
        let first: JSON = [["say": "お電話代わりました、田中です。", "read": "おでんわ かわりました、たなか です。", "means": "电话换我接了，我是田中。"]]
        let next: JSON = [["say": "はい、本人です。", "read": "はい、ほんにん です。", "means": "是的，是本人。"],
                          ["say": "個室が空いていれば、お願いします。", "read": "こしつ が あいていれば、おねがい します。", "means": "如果有包间的话，麻烦您安排。"]]
        job["handover"] = state.map { ["state": .string($0), "from": "701", "by": "owner", "cue": $0 == "talking" ? next : first] }
        publish()
        guard state == "talking" else { return }
        line(6, "callee", "ご本人様でいらっしゃいますか。", "是本人吗？")
        line(7, "owner", "はい、お電話代わりました。田中です。", "是的，电话换我接了，我是田中。")
    }

    private func line(_ id: Int, _ side: String, _ text: String, _ translation: String) {
        let at = Date.now.timeIntervalSince1970 - (job["since"]?.double ?? 0)
        let line: [String: JSON] = ["id": .number(Double(id)), "side": .string(side), "text": .string(text), "at": .number(at)]
        send(["t": "ai.lines", "job": job["job"] ?? "", "items": [.object(line)]])
        Task {
            try? await Task.sleep(for: .milliseconds(700))
            send(["t": "ai.lines", "job": job["job"] ?? "", "items": [.object(line.merging(["translation": .string(translation)]) { $1 })]])
        }
    }

    private func finish(summary: Bool) {
        job["question"] = nil
        phase(summary ? "done" : "summing", ["result": ["reason": "finished", "seconds": 134]])
        if summary { job["outcome"] = Self.outcome }
        if summary, job["rehearsal"]?.bool != true { job["review"] = Self.review }
    }

    /// A finished job is used again.
    private func forgetCall() {
        for key in ["again", "outcome", "review", "result", "notes", "since", "who"] { job[key] = nil }
    }

    private func run(_ steps: @escaping () async throws -> Void) {
        script?.cancel()
        script = Task { try? await steps() }
    }

    // MARK: From the app

    func receive(_ m: JSON) {
        if m["t"]?.string == "ai.feedback" { return learn(m) }
        defer { if let ref = m["ref"] { send(["t": "ai.ok", "ref": ref]) } }
        switch m["t"]?.string {
        case "ai.new":
            begin(id: m["job"]?.string ?? id, request: m["request"]?.string ?? "")
            plan(Self.plan)
        case "ai.answer":
            forgetCall()
            phase("planning")
            plan(Self.answered)
        case "ai.number":
            forgetCall()
            phase("ready")
            setBrief("number", m["number"] ?? "")
            setBrief("number_source", "owner")
            publish()
        case "ai.dial":
            job["rehearsal"] = m["rehearse"]
            forgetCall()
            phase("calling", ["line": "dialing"])
            publish()
            run { [self] in
                try await Task.sleep(for: .seconds(1))
                job["line"] = "ringing"
                publish()
                try await Task.sleep(for: .seconds(2))
                call(asking: nil)
                talk()
            }
        case "ai.reply", "ai.steer", "ai.say", "ai.keys", "ai.bye":
            let kind = ["ai.reply": "answer", "ai.steer": "steer", "ai.say": "say", "ai.keys": "keys"][m["t"]?.string ?? ""] ?? "bye"
            let note: JSON = ["kind": .string(kind), "text": m["text"] ?? m["digits"] ?? "", "at": .number(Date.now.timeIntervalSince1970), "by": "owner"]
            job["notes"] = .array((job["notes"]?.array ?? []) + [note])
            if kind == "answer" { job["question"] = nil }
            publish()
            if kind == "bye" { end() }
        case "ai.hangup":
            end()
        case "ai.takeover":
            handOver("ringing")
            run { [self] in
                try await Task.sleep(for: .seconds(3))
                handOver("talking")
            }
        case "ai.back":
            handOver("returning")
            run { [self] in
                try await Task.sleep(for: .seconds(2))
                handOver(nil)
            }
        case "ai.delete":
            if m["job"] == job["job"] { job = [:] } else { others.removeAll { $0["job"] == m["job"] } }
            publish()
        case "ai.learn":
            run { [self] in
                try await Task.sleep(for: .seconds(2))
                send(Self.changes)
            }
        case "ai.keep":
            if m["yes"]?.bool == true { me["items"] = .array((me["items"]?.array ?? []) + [["label": "忌口", "value": "不吃生的贝类", "ask_first": false]]) }
            publish()
        case "ai.set":
            for key in ["name", "callback", "language", "voice"] { if let v = m[key] { me[key] = v } }
            var items = me["items"]?.array ?? []
            if let item = m["item"] {
                if let i = items.firstIndex(where: { $0["label"] == item["label"] }) { items[i] = item } else { items.append(item) }
            }
            items.removeAll { $0["label"] == m["forget"] }
            me["items"] = .array(items)
            publish()
        case "ai.unlearn":
            me["lessons"] = .array((me["lessons"]?.array ?? []).filter { $0["id"] != m["id"] })
            publish()
        case "ai.sample":
            let voice = m["voice"] ?? ""
            if voice == "sota" {
                send(["t": "ai.sample", "voice": voice, "error": "This sample is not ready yet."])
            } else {
                send(["t": "ai.sample", "voice": voice, "data": .string(Self.beep.base64URL)])
            }
        default:
            break
        }
    }

    /// It takes the owner's opinion up, and then looks at the call. Figures are
    /// no matter of how to talk: from these it learns nothing.
    private func learn(_ m: JSON) {
        run { [self] in
            try await Task.sleep(for: .seconds(1.5))
            let ref = m["ref"] ?? ""
            send(["t": "ai.ok", "ref": ref])
            try await Task.sleep(for: .seconds(3))
            if m["text"]?.string?.contains(where: \.isNumber) == true {
                return send(["t": "ai.error", "ref": ref, "message": "Nothing in this is about how to talk on the phone, so nothing was learned."])
            }
            let lesson: JSON = ["id": .string(UUID().uuidString), "text": m["text"] ?? "", "used": true, "by": "owner"]
            me["lessons"] = .array([lesson] + (me["lessons"]?.array ?? []))
            if var review = job["review"]?.object {
                review["bad"] = .array([m["text"] ?? ""] + (review["bad"]?.array ?? []))
                job["review"] = .object(review)
            }
            publish()
        }
    }

    private func plan(_ plan: [String: JSON]) {
        publish()
        run { [self] in
            try await Task.sleep(for: .seconds(3))
            phase("ready", plan)
            publish()
        }
    }

    private func end() {
        run { [self] in
            job["line"] = "ended"
            publish()
            try await Task.sleep(for: .seconds(0.5))
            finish(summary: false)
            publish()
            try await Task.sleep(for: .seconds(3))
            finish(summary: true)
            publish()
        }
    }
}

// MARK: - What it says

extension AssistantDemo {
    private static let profile: [String: JSON] = [
        "t": "ai.me", "name": "田中", "callback": "09000000000", "language": "Simplified Chinese", "voice": "misaki", "phone": true,
        "items": [["label": "过敏", "value": "对虾过敏", "ask_first": false],
                  ["label": "常用人数", "value": "一般是 2 位", "ask_first": false],
                  ["label": "住址", "value": "东京都千代田区 0-0-0", "ask_first": true],
                  ["label": "生日", "value": "1 月 1 日", "ask_first": true]],
        "lessons": [["id": "l1", "text": "事情谈妥就道谢挂断，不要再逐项确认一遍", "used": true, "by": "owner"],
                    ["id": "l2", "text": "开场先说来意，再报名字", "used": true, "by": "calls"],
                    ["id": "l3", "text": "对方会一项一项地问，等问到再答", "used": true, "by": "calls", "callee": "居酒屋 さくら亭"],
                    ["id": "l4", "text": "对方查东西的时候不要出声", "used": false, "by": "calls"]],
        "voices": [["key": "shida", "about": "man, GPT-Live's own", "gender": "m"],
                   ["key": "harema", "about": "woman, GPT-Live's own", "gender": "f"],
                   ["key": "misaki", "about": "woman in her 30s, calm and warm", "gender": "f"],
                   ["key": "yui", "about": "woman in her 20s, bright and friendly", "gender": "f"],
                   ["key": "kenji", "about": "man in his 40s, low and composed", "gender": "m"],
                   ["key": "sota", "about": "man in his 20s, light and easygoing", "gender": "m"]],
    ]

    private static let brief: [String: JSON] = [
        "callee": "居酒屋 さくら亭", "number": "0300000000", "number_source": "https://sakuratei.example/access", "language": "Japanese",
        "objective": "预订 12 月 26 日（周六）晚上 8 点，4 位，尽量要包间。",
        "ask": ["12 月 26 日 20:00 是否有 4 人的位子", "有没有包间，是否另外收费", "取消预约的截止时间"],
        "facts": ["预约人：田中", "人数：4 位", "对虾过敏"],
        "limits": ["同意每人超过 6000 日元的套餐", "提供信用卡信息"],
        "background": ["周六 17:00–24:00 营业，最后点单 23:00（官网）", "电话预约受理时间为 15:00 以后（官网）"],
        "opening": "お忙しいところ恐れ入ります。田中さんの代わりにお電話しております、AIアシスタントです。12月26日の土曜日、夜8時から4名で予約をお願いできますでしょうか。",
        "likely_questions": [["question": "可以留个联系电话吗？", "answer": "090-0000-0000"], ["question": "要点套餐吗？", "answer": ""]],
    ]

    private static let answered: [String: JSON] = [
        "brief": .object(brief.merging(["owner_questions": []]) { $1 }),
        "consent": [["label": "住址", "value": "东京都千代田区 0-0-0"]],
        "warning": "",
    ]

    private static let plan: [String: JSON] = [
        "brief": .object(brief.merging(["owner_questions": [
            ["question": "如果 8 点没有位子，可以改到几点？", "why": "周六晚上可能已经订满", "suggestions": ["7 点到 9 点都可以", "只能 8 点", "改到周日同一时间"], "required": true, "lasting": false],
            ["question": "预算大概是每人多少？", "why": "店家可能会推荐套餐", "suggestions": ["5000 日元以内", "不限"], "required": false, "lasting": false],
        ]]) { $1 }),
        "consent": [["label": "住址", "value": "东京都千代田区 0-0-0"], ["label": "生日", "value": "1 月 1 日"]],
        "warning": "navi-dial number: charged per minute, not covered by flat-rate plans",
    ]

    private static let lines: [JSON] = [
        ["id": 1, "side": "callee", "text": "はい、居酒屋さくら亭でございます。", "translation": "您好，这里是居酒屋樱花亭。", "at": 1],
        ["id": 2, "side": "assistant", "text": "お忙しいところ恐れ入ります。田中さんの代わりにお電話しております、AIアシスタントです。12月26日の土曜日、夜8時から4名で予約をお願いできますでしょうか。",
         "translation": "百忙之中打扰了。我是代田中打电话的 AI 助理。想预订 12 月 26 日周六晚上 8 点，4 位。", "at": 4],
        ["id": 3, "side": "callee", "text": "26日の夜8時、4名様ですね。お席はご用意できます。", "translation": "26 日晚上 8 点，4 位对吧。有位子。", "at": 18],
        ["id": 4, "side": "assistant", "text": "ありがとうございます。できれば個室をお願いしたいのですが、空いていますでしょうか。", "translation": "谢谢。如果可以的话想要包间，请问还有空吗？", "at": 28],
        ["id": 5, "side": "callee", "text": "個室ですね。", "translation": "包间是吧。", "at": 36],
    ]

    private static var question: JSON {
        ["id": 1, "question": "包间只有吸烟席，可以吗？不行的话，禁烟的普通座位还有空。", "suggestions": ["可以，就要包间", "不要，换成禁烟的普通座位", "问问能不能不抽烟用包间"],
         "locked": "", "until": .number(Date.now.timeIntervalSince1970 + 84)]
    }

    private static var lockedQuestion: JSON {
        ["id": 2, "question": "对方要登记住址，可以告诉他们吗？", "suggestions": ["可以", "不可以"], "locked": "住址", "until": .number(Date.now.timeIntervalSince1970 + 84)]
    }

    private static let outcome: JSON = [
        "status": "done", "summary": "已订好 12 月 26 日（周六）晚上 8 点，4 位，禁烟的普通座位。包间只有吸烟席，所以没有要。",
        "answers": ["20:00 的位子：有", "包间：只有吸烟席，不另外收费", "取消截止：前一天 18:00 之前"],
        "agreed": ["12 月 26 日（周六）20:00，4 位，以“田中”的名字预订", "座位保留 15 分钟"],
        "follow_ups": ["如需取消，12 月 25 日 18:00 之前打电话告诉店家"],
    ]

    private static let review: JSON = [
        "good": ["一开口就说清了日期、时间和人数"], "bad": ["位子订好以后，又把日期和人数重复了一遍", "对方查包间时插了一次话"],
        "seconds": 112, "share": 61, "after": 19,
    ]

    private static let changes: JSON = [
        "t": "ai.changes", "id": "demo", "items": [["label": "忌口", "old": "", "new": "不吃生的贝类", "ask_first": false],
                                                  ["label": "住址", "old": "东京都千代田区 0-0-0", "new": "东京都千代田区 1-1-1", "ask_first": true]],
        "forget": ["常用人数"], "refused": ["银行卡号"],
    ]

    private static var earlier: [JSON] {
        let now = Date.now.timeIntervalSince1970
        return [
            ["job": "e1", "at": .number(now - 90_000), "phase": "done", "callee": "みほん歯科", "number": "0300000001", "request": "把周四的洗牙改到下周",
             "status": "done", "summary": "已改到下周二 10:30，仍由同一位医生负责。", "rehearsal": false],
            ["job": "e2", "at": .number(now - 180_000), "phase": "done", "callee": "みほん電機 修理窓口", "number": "0300000002", "request": "问一下洗衣机什么时候能修好",
             "status": "callback", "summary": "零件还没到，对方会在周五之前确认，需要再打一次。", "rehearsal": false],
            ["job": "e3", "at": .number(now - 260_000), "phase": "done", "callee": "居酒屋 さくら亭", "number": "0300000000", "request": "问周日营不营业", "status": "", "summary": "", "rehearsal": false],
            ["job": "e4", "at": .number(now - 700_000), "phase": "done", "callee": "みほん宅配センター", "number": "0300000003", "request": "改包裹的投递时间",
             "status": "partly", "summary": "包裹已改到周六上午；不能指定具体时间。", "rehearsal": true],
        ]
    }

    /// One second of a 440 Hz tone, in place of a voice.
    private static var beep: Data {
        let rate = 16_000
        let samples = (0..<rate).map { Int16(6000 * sin(Double($0) * 2 * .pi * 440 / Double(rate))) }
        func bytes<T: FixedWidthInteger>(_ v: T) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        var d = Data("RIFF".utf8) + bytes(UInt32(36 + rate * 2)) + Data("WAVEfmt ".utf8) + bytes(UInt32(16)) + bytes(UInt16(1)) + bytes(UInt16(1))
        d += bytes(UInt32(rate)) + bytes(UInt32(rate * 2)) + bytes(UInt16(2)) + bytes(UInt16(16)) + Data("data".utf8) + bytes(UInt32(rate * 2))
        for s in samples { d += bytes(s) }
        return d
    }
}
#endif
