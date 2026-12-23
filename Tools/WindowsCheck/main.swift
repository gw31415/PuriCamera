import Security
import Foundation
import Network

struct Failure: Error { init(_ message: String) {} }

func report(_ text: String) {
  FileHandle.standardOutput.write(Data((text + "\n").utf8))
}

precondition(Pair.query(.mac)[kSecAttrAccount as String] as? String == "peer")
precondition(Desktop.windows.account != Desktop.mac.account)
let a = UUID(), b = UUID()
var session = VideoSession()
let hello = Packet(kind: "videoHello", videoVersion: 1)
let token = session.join(a, hello)!
var other = Packet(kind: "videoHello", videoVersion: 1, videoSession: token)
precondition(session.join(b, other) == token)
other.operation = 1
precondition(session.commit(b, other))
var restore = hello
restore.videoSession = token
restore.operation = 2
precondition(session.commit(a, restore))
precondition(!session.commit(b, other))
session.leave(a)
session.leave(b)
precondition(session.session == nil)

let phone = Introduction(phone: true, desktop: .windows)
var listeners = [NWListener]()
var links = [Link]()
func listen(_ params: NWParameters, _ setup: @escaping (Link) -> Void) throws {
  params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
  let l = try NWListener(using: params)
  listeners.append(l)
  l.stateUpdateHandler = { state in
    if case .ready = state { report(String(l.port!.rawValue)) }
    if case .failed(let error) = state { fatalError(error.localizedDescription) }
  }
  l.newConnectionHandler = { c in
    let link = Link(c)
    links.append(link)
    setup(link)
    link.start()
  }
  l.start(queue: work)
}

func serve(_ code: String) throws {
  try listen(Pair.parameters(code, false)) { link in
    let id = UUID()
    var request: Packet?
    link.packet = { p in
      if let token = session.join(id, p) {
        link.send(Packet(kind: "videoWelcome", id: p.id, videoVersion: 1, videoSession: token))
        return
      }
      precondition(session.matches(id, p))
      switch p.kind {
      case "prepare":
        request = p
        link.send(Packet(kind: "frame", id: p.id, seq: 7, image: try! Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])), videoSession: p.videoSession, usage: p.usage))
      case "ping": link.send(Packet(kind: "pong", id: p.id, videoSession: p.videoSession))
      case "commit":
        precondition(request != nil && session.commit(id, p))
        link.send(Packet(kind: "ack", id: p.id, videoSession: p.videoSession, operation: p.operation))
      default: fatalError()
      }
    }
  }
}

try listen(.tcp) { link in
  link.opened = { link.send(Packet(kind: "commitKey", image: phone.digest, videoVersion: 1)) }
  link.packet = { p in
    switch p.kind {
    case "commitKey":
      precondition(p.videoVersion == 1)
      phone.commitment = p.image
      link.send(Packet(kind: "reveal", image: phone.pub))
    case "reveal":
      try! phone.reveal(p.image!)
      report(phone.check!)
    case "approve":
      try! phone.accept(p.image!)
      link.send(Packet(kind: "approve", image: phone.approve()!))
      try! serve(phone.result!)
    default: fatalError()
    }
  }
}
dispatchMain()
