#!/bin/bash
# Command rules for free voice control. No microphone, model or phone needed.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/main.swift" <<'SWIFT'
import Foundation
func expect(_ spoken: String, _ commands: [FreeCommand]) {
    let result = FreeCommand.parse(spoken)
    precondition(result == commands, "\(spoken) -> \(result)")
}
expect("Open YouTube", [.open("YouTube")])
expect("please open the Calculator app.", [.open("Calculator app")])
expect("open WhatsApp", [.open("WhatsApp")])
expect("okay so open YouTube", [.open("YouTube")])
expect("open YouTube open YouTube", [.open("YouTube")])
precondition(FreeCommand.appNames("Calculator app") == ["calculator app", "calculator"])
precondition(FreeCommand.appNames("What’s app") == ["whats app", "whats"])
precondition(FreeCommand.appNames("Tick Tock") == ["tiktok", "tick tock"])
precondition(FreeCommand.hint("open this")?.contains("name") == true && FreeCommand.hint("nice weather today") == nil)
expect("Can you launch Apple Maps please", [.open("Apple Maps")])
expect("tap on the Settings", [.tap("Settings", nil)])
expect("Tap second Reply", [.tap("Reply", 2)])
expect("scroll down", [.scroll(.down)])
expect("Scroll up", [.scroll(.up)])
expect("swipe left", [.swipe(.left)])
expect("Go home", [.home])
expect("go back", [.back])
expect("press enter", [.returnKey])
expect("volume up", [.volumeUp])
expect("Type Hello then goodbye", [.type("Hello then goodbye")])
expect("open YouTube then scroll down", [.open("YouTube"), .scroll(.down)])
expect("Open Notes, and then tap Search", [.open("Notes"), .tap("Search", nil)])
expect("stop", [.cancel])
expect("Stop listening", [.end])
expect("Sky, find lofi music on YouTube", [.ask("find lofi music on YouTube")])
expect("Hey Sky open YouTube and search for cats", [.ask("open YouTube and search for cats")])
expect("Sky open YouTube", [.open("YouTube")])
expect("Sky phone scroll down", [.scroll(.down)])
// Conversation, half-understood sequences and empty requests do nothing.
for quiet in ["", "sky", "hey there", "I will open it later", "the sky is blue today", "yes I am home",
              "open", "tap", "open this", "open it", "open YouTube then do a dance", "stopping by later"] { expect(quiet, []) }

let labels = [ScreenLabel(text: "Settings", x: 0.2, y: 0.1), ScreenLabel(text: "Wi-Fi", x: 0.2, y: 0.3),
              ScreenLabel(text: "Reply", x: 0.2, y: 0.7), ScreenLabel(text: "Reply", x: 0.2, y: 0.5),
              ScreenLabel(text: "Search or enter website", x: 0.5, y: 0.9), ScreenLabel(text: "Subscriptions", x: 0.7, y: 0.95)]
@MainActor func match(_ text: String, _ position: Int? = nil) -> LabelMatch { .find(text, position: position, in: labels) }
precondition(match("settings") == .one(labels[0]))
precondition(match("wi fi") == .one(labels[1]))
precondition(match("search") == .one(labels[4]))
precondition(match("subscription") == .one(labels[5]))
precondition(match("reply") == .several(2))
precondition(match("reply", 1) == .one(labels[3]) && match("reply", 2) == .one(labels[2]) && match("reply", 3) == .several(2))
precondition(match("camera") == .none && match("!!") == .none && match("ok") == .none)
for risky in ["Send", "Buy Now", "Delete Photo", "Sign Out", "Allow Once", "Turn Off"] { precondition(LabelMatch.needsOwner(risky), risky) }
for safe in ["Search", "Library", "Settings", "Home"] { precondition(!LabelMatch.needsOwner(safe), safe) }
@MainActor func reply(_ text: String) -> CloudAction? { .parse(text, labels: labels) }
@MainActor func check() {
    precondition(reply(#"{"action":"open","text":"YouTube"}"#) == .run(.open("YouTube")))
    precondition(reply(#"{"action":"tap","id":2}"#) == .tapLabel(labels[1]))
    precondition(reply(#"{"action":"tap","id":"1"}"#) == .tapLabel(labels[0]))
    precondition(reply(#"{"action":"tap","x":500,"y":300}"#) == .tapPoint(x: 0.5, y: 0.3))
    precondition(reply(#"{"action":"tap","x":0.5,"y":0.3}"#) == .tapPoint(x: 0.5, y: 0.3))
    precondition(reply("<think>{maybe} {\"action\":\"home\"}</think>```json\n{\"action\":\"answer\",\"text\":\"A \\\"red\\\" {car}\"}\n```") == .say("A \"red\" {car}"))
    precondition(reply(#"{"action":"scroll_down"}"#) == .run(.scroll(.down)) && reply(#"{"action":"done"}"#) == .done(""))
    for bad in ["", "tap the button", "{}", #"{"action":"buy"}"#, #"{"action":"tap","id":99}"#, #"{"action":"tap","id":0}"#,
                #"{"action":"tap","x":500,"y":5}"#, #"{"action":"tap","x":-5,"y":300}"#, #"{"action":"type","text":" "}"#,
                #"{"action":"open""#] { precondition(reply(bad) == nil, bad) }
    let send = [ScreenLabel(text: "Send", x: 0.9, y: 0.9), ScreenLabel(text: "search", x: 0.88, y: 0.93)]
    precondition(CloudAction.risky(x: 0.95, y: 0.91, labels: send) != nil && CloudAction.risky(x: 0.2, y: 0.91, labels: send) == nil)
    precondition(CloudAction.canSubmit(send) && !CloudAction.canSubmit([send[0]]) && !CloudAction.canSubmit(labels))
}
check()
@MainActor func checkLive() throws {
    func json(_ text: String) -> [String: Any] { (try! JSONSerialization.jsonObject(with: Data(text.utf8))) as! [String: Any] }
    let setup = json(try GeminiWire.setup(model: "gemini-3.8-live", handle: "abc"))["setup"] as! [String: Any]
    precondition(setup["model"] as? String == "models/gemini-3.8-live")
    precondition((setup["generationConfig"] as? [String: Any])?["responseModalities"] as? [String] == ["AUDIO"])
    precondition((setup["sessionResumption"] as? [String: Any])?["handle"] as? String == "abc")
    let tools = ((setup["tools"] as! [[String: Any]])[0]["functionDeclarations"]) as! [[String: Any]]
    precondition(tools.count == 7 && tools.allSatisfy { $0["behavior"] as? String == "BLOCKING" })
    func events(_ text: String) -> [GeminiEvent] { GeminiWire.events(Data(text.utf8)) }
    precondition(events(#"{"setupComplete":{}}"#) == [.ready] && events("nonsense").isEmpty && events("{}").isEmpty)
    precondition(events(#"{"serverContent":{"modelTurn":{"parts":[{"inlineData":{"mimeType":"audio/pcm;rate=24000","data":"AAE="}}]},"outputTranscription":{"text":"Hi"}}}"#) == [.audio(Data([0, 1])), .said("Hi")])
    precondition(events(#"{"serverContent":{"interrupted":true}}"#) == [.interrupted])
    precondition(events(#"{"serverContent":{"inputTranscription":{"text":"open"},"turnComplete":true}}"#) == [.heard("open"), .turnDone])
    let tap = GeminiCall(id: "1", name: "tap", text: "Reply", x: 210, y: 690)
    precondition(events(#"{"toolCall":{"functionCalls":[{"id":"1","name":"tap","args":{"text":"Reply","x":210,"y":"690"}}]}}"#) == [.calls([tap])])
    precondition(events(#"{"toolCallCancellation":{"ids":["1"]}}"#) == [.cancelled(["1"])])
    precondition(events(#"{"sessionResumptionUpdate":{"newHandle":"h","resumable":true}}"#) == [.resume("h")])
    precondition(events(#"{"sessionResumptionUpdate":{"resumable":false}}"#).isEmpty && events(#"{"goAway":{"timeLeft":"5s"}}"#) == [.closingSoon])
    // The nearest of two identical buttons.
    precondition(GeminiWire.target(tap, in: labels) == labels[2])
    precondition(GeminiWire.target(GeminiCall(id: "", name: "tap", text: "Camera", x: 200, y: 200), in: labels) == nil)
    precondition(GeminiWire.point(GeminiCall(id: "", name: "tap", text: "", x: 500, y: 5)) == nil)
    precondition(GeminiWire.permission(for: "Library", ownerSaid: "") == .fine)
    precondition(GeminiWire.permission(for: "Send", ownerSaid: "what is this") == .askOwner)
    precondition(GeminiWire.permission(for: "Send", ownerSaid: "okay, send it") == .fine)
    for label in ["Buy Now", "Delete", "Pay with card"] { precondition(GeminiWire.permission(for: label, ownerSaid: "buy pay delete") == .byHand, label) }
    var resampler = VoiceResampler(from: 48_000)
    let sound = [Float](repeating: 0.5, count: 4_800)
    let pcm = sound.withUnsafeBufferPointer { resampler.convert($0, silent: false) }
    precondition(pcm.count == 3_200 && resampler.rate == 16_000 && pcm.withUnsafeBytes { $0.load(as: Int16.self) } == 16_383)
    let quiet = sound.withUnsafeBufferPointer { resampler.convert($0, silent: true) }
    precondition(quiet.count == 3_200 && quiet.allSatisfy { $0 == 0 })
    precondition(VoiceResampler(from: 8_000).rate == 8_000)
}
try checkLive()
print("Gemini Live passed: setup, events, nearest button, owner permission and audio.")
print("Online AI replies passed: actions, positions, bad replies, risky buttons and submit rules.")
print("Free voice commands passed: parsing, ignored conversation, label matching and owner-only actions.")
SWIFT
swiftc -swift-version 6 Examples/CellUseDemo/{FreeCommand,CloudStep,GeminiWire}.swift "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"
