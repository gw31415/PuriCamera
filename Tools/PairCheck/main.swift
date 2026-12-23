import Foundation
struct Failure: Error {init(_ text:String){}}

for _ in 0..<100 {
  let mac = Introduction(phone: false)
  let phone = Introduction(phone: true)
  mac.commitment = phone.digest
  phone.commitment = mac.digest
  try mac.reveal(phone.pub)
  try phone.reveal(mac.pub)
  precondition(mac.check?.count == 6 && phone.check == mac.check)
  try phone.accept(mac.approve()!)
  precondition(phone.result == nil && mac.result == nil)
  try mac.accept(phone.approve()!)
  precondition(mac.result != nil && mac.result == phone.result)
}
for present in [true, false] {
  for cooling in [true, false] {
    precondition(Route.auto.useUSB(present: present, cooling: cooling) == (present && !cooling))
    precondition(Route.wired.useUSB(present: present, cooling: cooling))
    precondition(!Route.wireless.useUSB(present: present, cooling: cooling))
  }
}
print("100 pairing exchanges and 12 route cases passed")

import Network

// Simulate iproxy accepting before the phone is ready, then forwarding to a peer.
// Stop at the comparison screen so this test never changes the user's Keychain.
func waitUntil(_ ready: () -> Bool) {
  let deadline = Date().addingTimeInterval(8)
  while !ready() {
    precondition(Date() < deadline, "Timed out waiting for pairing")
    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
  }
}

func checkUSB(_ route: Route) throws {
  let flow = Enrollment()
  flow.pairingRoute = route
  flow.usbPhones = { ["test-phone"] }
  let params = NWParameters.tcp
  params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
  let listener = try NWListener(using: params)
  let peer = Introduction(phone: true)
  var incoming: Link?
  var count = 0
  listener.newConnectionHandler = { c in
    count += 1
    if count == 1 {
      c.cancel()
      return
    }
    let link = Link(c)
    incoming = link
    link.packet = { [weak link] packet in
      switch packet.kind {
      case "commitKey":
        peer.commitment = packet.image
        link?.send(Packet(kind: "commitKey", image: peer.digest))
      case "reveal":
        try! peer.reveal(packet.image!)
        link?.send(Packet(kind: "reveal", image: peer.pub))
      default: preconditionFailure()
      }
    }
    link.start()
  }
  listener.start(queue: work)
  waitUntil { listener.port != nil }
  let process = Process()
  process.executableURL = URL(fileURLWithPath: "/bin/sleep")
  process.arguments = ["15"]
  flow.forwardUSB = { id, destination in
    precondition(id == "test-phone" && destination == 49723 && destination != port)
    try process.run()
    return (process, listener.port!.rawValue)
  }
  flow.begin()
  waitUntil { !flow.digits.isEmpty }
  work.sync {
    precondition(count == 2 && flow.digits == peer.check)
  }
  flow.cancel()
  waitUntil { !flow.busy && !process.isRunning }
  work.sync {
    incoming?.close()
    listener.cancel()
  }
}
try checkUSB(.auto)
try checkUSB(.wired)
print("USB loopback retry, comparison and cancellation passed")
