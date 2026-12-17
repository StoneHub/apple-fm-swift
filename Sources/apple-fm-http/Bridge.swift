import AppleFM
import Darwin
import Foundation
import FoundationModels
import XPC

@available(macOS 26.0, *)
@Generable
private struct TranscriptionReply {
    @Guide(description: "The cleaned transcript text.")
    var transcription: String
}

@main
struct Bridge {
    static let modelID = "apple-foundation-model"
    static let client = AppleFMClient()

    static func main() async {
        var unused: Int32 = -1
        var count = 0
        var activation: Int32 = 0
        let descriptors: UnsafeMutablePointer<Int32>? = withUnsafeMutablePointer(to: &unused) { placeholder in
            // Darwin imports the out parameter as a pointer to a non-optional pointer.
            var output = placeholder
            activation = launch_activate_socket("HTTP", &output, &count)
            return output == placeholder ? nil : output
        }
        guard activation == 0, let descriptors else {
            FileHandle.standardError.write(Data("apple-fm-http requires the launchd HTTP socket (error \(activation)).\n".utf8))
            return
        }
        defer { free(descriptors) }
        guard count == 1 else { return }
        let listener = descriptors[0]
        defer { close(listener) }

        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &length) }
        }
        guard result == 0, address.sin_family == AF_INET,
              address.sin_addr.s_addr == in_addr_t(INADDR_LOOPBACK).bigEndian else { return }
        let authority = "127.0.0.1:\(UInt16(bigEndian: address.sin_port))"

        // One inference at a time. After a short burst, exit and leave the listener to launchd.
        while waitForInput(listener, milliseconds: 2000) {
            let connection = accept(listener, nil, nil)
            guard connection >= 0 else { return }
            // Don't keep the bridge alive if the framework stalls past T3's request timeout.
            alarm(110)
            defer {
                alarm(0)
                close(connection)
            }
            var noSignal: Int32 = 1
            setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
            var sendTimeout = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(connection, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout, socklen_t(MemoryLayout<timeval>.size))
            do {
                let request = try HTTPRequest(socket: connection, authority: authority)
                await respond(to: request).send(to: connection)
            } catch let failure as HTTPFailure {
                failure.response.send(to: connection)
            } catch {
                HTTPFailure.badRequest.response.send(to: connection)
            }
        }
    }

    private struct ChatRequest: Decodable {
        struct Message: Decodable {
            let role: String
            let content: String
        }

        let model: String
        let messages: [Message]
        let stream: Bool?
    }

    private static func respond(to request: HTTPRequest) async -> HTTPResponse {
        switch (request.method, request.path) {
        case ("GET", "/v1/models"):
            return HTTPResponse(json: [
                "object": "list",
                "data": [["id": modelID, "object": "model", "name": "Apple Intelligence"]]
            ])
        case ("POST", "/v1/chat/completions"):
            return await complete(request.body)
        default:
            return HTTPFailure(status: "404 Not Found", code: "not_found", message: "Unknown endpoint.").response
        }
    }

    private static func complete(_ body: Data) async -> HTTPResponse {
        guard let request = try? JSONDecoder().decode(ChatRequest.self, from: body),
              request.stream != true, request.messages.count == 1,
              let message = request.messages.first, message.role == "user",
              !message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return HTTPFailure(status: "400 Bad Request", code: "invalid_request", message: "Send one user text message without streaming.").response
        }
        guard request.model == modelID else {
            return HTTPFailure(status: "404 Not Found", code: "model_not_found", message: "Unknown model. See /v1/models.").response
        }
        do {
            guard #available(macOS 26, *) else { throw AppleFMError.unavailable(.unsupportedOS) }
            let text: String
            if let cleanup = TranscriptionCleanupPrompt.parse(message.content) {
                let reply = try await client.generateStructured(
                    instructions: cleanup.instructions,
                    prompt: cleanup.prompt,
                    generating: TranscriptionReply.self,
                    permissiveContentTransformations: true,
                    reportContextLimit: true
                )
                guard let encoded = TranscriptionCleanupPrompt.encodeReply(reply.transcription) else {
                    throw AppleFMError.generationFailed
                }
                text = encoded
            } else {
                text = try await client.generateText(prompt: message.content, reportContextLimit: true)
            }
            return HTTPResponse(json: [
                "id": "chatcmpl-\(UUID().uuidString)",
                "object": "chat.completion",
                "created": Int(Date().timeIntervalSince1970),
                "model": modelID,
                "choices": [[
                    "index": 0,
                    "message": ["role": "assistant", "content": text],
                    "finish_reason": "stop"
                ]]
            ])
        } catch is AppleFMContextLimitError {
            return HTTPFailure(
                status: "400 Bad Request", code: "context_length_exceeded",
                message: "The request exceeds Apple Intelligence's context window. Shorten the input and retry."
            ).response
        } catch AppleFMError.unavailable(let reason) {
            return HTTPFailure(
                status: "503 Service Unavailable", code: reason.rawValue,
                message: "Apple Intelligence is unavailable (\(reason.rawValue))."
            ).response
        } catch {
            return HTTPFailure(status: "500 Internal Server Error", code: "generation_failed", message: "Apple Intelligence could not generate a reply.").response
        }
    }
}
