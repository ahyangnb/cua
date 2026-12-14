import Foundation

// LocalVM: HTTP handlers for agent screen/input control.

struct ScreenshotResponse: Codable {
    let width: Int
    let height: Int
    let mimeType: String
    let data: String
}

struct InputRequestBody: Codable {
    let actions: [VMInputAction]?
    let storage: String?
}

struct InputResponse: Codable {
    let ok: Bool
    let performed: [String]
}

extension Server {
    func handleScreenshot(name: String, storage: String?, maxWidth: Int?, format: String, quality: Double? = nil) async -> HTTPResponse {
        do {
            // format: png | jpeg | json (json wraps the image; add ?quality=0.7 for JPEG inside json)
            let wantsJPEG = format == "jpeg" || format == "jpg" || quality != nil
            let shot = try await VMControl.screenshot(
                name: name, storage: storage, maxWidth: maxWidth,
                jpegQuality: wantsJPEG ? (quality ?? 0.75) : nil)
            if format == "json" {
                return try HTTPResponse.json(ScreenshotResponse(
                    width: shot.width, height: shot.height, mimeType: shot.mimeType,
                    data: shot.png.base64EncodedString()))
            }
            return HTTPResponse(
                statusCode: .ok,
                headers: [
                    "Content-Type": shot.mimeType,
                    "X-Screen-Width": "\(shot.width)",
                    "X-Screen-Height": "\(shot.height)",
                ],
                body: shot.png)
        } catch {
            return .badRequest(message: error.localizedDescription)
        }
    }

    func handleInput(name: String, storage: String?, body: Data?) async -> HTTPResponse {
        guard let body, !body.isEmpty else { return .badRequest(message: "body must be {\"actions\":[...]} or one action") }
        do {
            var actions: [VMInputAction]
            var bodyStorage: String? = nil
            if let wrapped = try? JSONDecoder().decode(InputRequestBody.self, from: body), let a = wrapped.actions {
                actions = a
                bodyStorage = wrapped.storage
            } else if let list = try? JSONDecoder().decode([VMInputAction].self, from: body) {
                actions = list
            } else {
                actions = [try JSONDecoder().decode(VMInputAction.self, from: body)]
            }
            let log = try await VMControl.perform(name: name, storage: storage ?? bodyStorage, actions: actions)
            return try HTTPResponse.json(InputResponse(ok: true, performed: log))
        } catch {
            return .badRequest(message: error.localizedDescription)
        }
    }
}
