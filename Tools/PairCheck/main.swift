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
