import Darwin
import Foundation

// LabBurst만 떼어 시험한다. 사용법: burst <주소> <포트> <인터페이스> <개수> <크기> <종류> [connected]
let arguments = CommandLine.arguments
var address = in6_addr()
inet_pton(AF_INET6, arguments[1], &address)
let interface = if_nametoindex(arguments[3])
let burst = LabBurst(id: 7, count: Int(arguments[4])!, size: Int(arguments[5])!, service: Int32(arguments[6])!,
                     isConnected: arguments.contains("connected"))
let place = LabBurst.place(withUnsafeBytes(of: address) { [UInt8]($0) }, port: UInt16(arguments[2])!, scope: interface)
print(String(data: try! JSONEncoder().encode(burst.send(to: place, through: interface)), encoding: .utf8)!)
