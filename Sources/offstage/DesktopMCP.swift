import Foundation
import OffstageKit

/// Optional stdio transport. Credentials are private to this process and never
/// appear in JSON-RPC messages. No access to grants made by the user's CLI.
extension DesktopCLI {
    private static let groups: [(String, String, [String])] = [
        ("session", "Request a scoped desktop, inspect it, send heartbeats, pause or close. list shows every display. Use a free one, with the arguments in its open field, before opening another. Leave width and height out unless the default is too small. sizes in list has the presets.",
            ["preflight","list","open","reserve","acquire","keep-alive","status","heartbeat","progress","pause","resume","close","action"]),
        ("window", "Bind the selected window, launch the specified app, or inspect session windows.",
            ["bind","launch","new-window","attach","detach","prepare-exit","suspend-window","rebind","begin-action","end-action","windows","controls","capabilities","position"]),
        ("input", "Use display points or one recent capture ID. Set target to the window reference. Verify posted actions separately.",
            ["activate","deactivate","move","relative","down","up","drag","click","scroll","text","key","key-down","key-up","press","set-value","verify"]),
        ("capture", "Request a clean PNG, read the latest JPEG or explicitly record a demo. Recordings are deleted after 30 days unless keep is called with the movie path.",
            ["capture","subscribe","frame","unsubscribe","record","stop-recording","keep"])
    ]
    private static let arguments = [
        "task","app","window","title","width","height","screen","ttl","follow","target","capture","x","y","toX","toY","steps",
        "dx","dy","button","count","modifiers","phase","momentum","text","code","control","menuBar","popups","id","expected","focused","cursor","fps","after","save",
        "strict","adapter","url","executable","pid","previous","wait","idle","mayHide","failed","ifIdle","arg","env","movie"
    ]
    static var tools: [DesktopValue] {
        groups.map { name, description, ops in
            var fields: DesktopFields = [:]
            let keys = Set(ops.flatMap { Array(DesktopRequest.arguments[$0] ?? []) })
            for key in arguments where keys.contains(key) {
                let type = flags.contains(key) ? "boolean" : numbers.contains(key) ? "number" : "string"
                if ops.contains("reserve") && ["app", "executable"].contains(key) {
                    fields[key] = .object(["description": "Absolute path. Only reserve accepts a list. Acquire selects one reserved path.",
                        "oneOf": .array([.object(["type":"string"]), .object(["type":"array","minItems":1,
                            "maxItems": .int(DesktopRequest.maximumReservationTargets), "items":.object(["type":"string"])])])])
                } else if ["arg", "env"].contains(key) {
                    fields[key] = .object(["type":"array","items":.object(["type":"string"]),
                                           "description":.string(key == "arg" ? "Arguments for launch." : "Environment variables for launch, as NAME=value.")])
                } else { fields[key] = .object(["type":.string(type)]) }
            }
            let properties: DesktopFields = [
                "op":.object(["type":"string","enum":.array(ops.map(DesktopValue.string))]),
                "session":.object(["type":"string","description":"Use the reservation for acquire and the returned child ID for its actions."]),
                "request":.object(["type":"string","description":"Stable ID for a single action."]),
                "generation":.object(["type":"integer"]),
                "args":.object(["type":"object","properties":.object(fields),"additionalProperties":false,
                    "description":"For open supply task and exactly one of app (absolute bundle path), executable (fresh peer) or window (numeric ID). Use strict for background placement."])
            ]
            return .object(["name":.string("desktop_" + name), "description":.string(description),
                "inputSchema": .object(["type":"object","properties":.object(properties),"required":.array(["op"]),"additionalProperties":false])])
        }
    }

    func serve() {
        var initialized = false
        while let line = readLine() {
            let request = line.utf8.count <= 2_097_152 ? try? JSONDecoder().decode(DesktopFields.self, from: Data(line.utf8)) : nil
            let id = request?["id"] ?? .null
            func reply(_ body: DesktopFields) {
                emit(["jsonrpc":"2.0","id":id,"result":.object(body)])
            }
            func error(_ code: Int, _ message: String) {
                emit(["jsonrpc":"2.0","id":id,"error":.object(["code":.int(code),"message":.string(message)])])
            }
            guard let request, request["jsonrpc"] == "2.0", let method = request["method"]?.text else {
                error(request == nil ? -32700 : -32600, "Invalid JSON-RPC request")
                continue
            }
            if id == .null { continue }
            switch method {
            case "initialize":
                initialized = true
                reply(["protocolVersion":"2025-06-18","capabilities":.object(["tools":.object([:])]),
                    "serverInfo":.object(["name":"offstage","version":"1.0"])])
            case "ping": reply([:])
            case "tools/list" where initialized: reply(["tools":.array(Self.tools)])
            case "tools/call" where initialized:
                guard let params = request["params"]?.fields, let name = params["name"]?.text,
                      let input = params["arguments"]?.fields, let op = input["op"]?.text,
                      input["args"]?.fields?["idle"] != "always",
                      Self.groups.contains(where: { name == "desktop_" + $0.0 && $0.2.contains(op) }),
                      (input["args"]?.fields ?? [:]).keys.allSatisfy(Self.arguments.contains)
                else { error(-32602, "Invalid tool or operation"); continue }
                var out: DesktopFields
                do { out = try call(input) } catch { out = failure(error) }
                var content: [DesktopValue] = []
                if let image = out.removeValue(forKey: "image"), let mime = out["mimeType"] {
                    content.append(.object(["type":"image","data":image,"mimeType":mime]))
                }
                let data = (try? JSONEncoder().encode(out)) ?? Data()
                content.insert(.object(["type":"text","text":.string(String(decoding:data,as:UTF8.self))]),at:0)
                reply(["content":.array(content),"structuredContent":.object(out),"isError":.bool(out["ok"] != true)])
            default: error(-32601, "Method unavailable")
            }
        }
    }
}
