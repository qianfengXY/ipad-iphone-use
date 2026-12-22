import CoreGraphics
import Foundation

/// Manual probe for the Mac backend: `mac-probe <op> '<json args>' [policy.json]`.
@main
enum MacDesktopProbe {
    static func main() {
        let input = CommandLine.arguments
        guard input.count >= 2 else {
            print("用法：mac-probe <op> '<JSON 参数>' [允许列表.json]")
            exit(2)
        }
        let fields = input.count > 2 ? input[2] : "{}"
        let policy = URL(fileURLWithPath: input.count > 3 ? input[3] : "/dev/null")
        do {
            guard let args = try JSONSerialization.jsonObject(with: Data(fields.utf8)) as? Object else {
                throw ServiceError("invalid_argument", "参数需要是 JSON 对象。")
            }
            // Standalone processes must initialize CoreGraphics before creating an SCContentFilter.
            _ = CGMainDisplayID()
            var reply = try MacDesktop(policy: policy).handle(op: input[1], args: args)
            if let image = reply["data"] as? String {
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("mac-probe.jpg")
                try Data(base64Encoded: image)?.write(to: file)
                reply["data"] = file.path
            }
            let data = try JSONSerialization.data(withJSONObject: reply, options: [.prettyPrinted, .sortedKeys])
            print(String(decoding: data, as: UTF8.self))
        } catch let error as ServiceError {
            print("错误 \(error.code)：\(error.message) \(error.details)")
            exit(1)
        } catch {
            print("错误：\(error)")
            exit(1)
        }
    }
}
