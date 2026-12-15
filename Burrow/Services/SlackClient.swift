import Foundation

/// Posts messages to Slack via `chat.postMessage` (and removes them with
/// `chat.delete`) with a bot token (xoxb-…) the user supplies. Needs the
/// `chat:write` scope, and the bot must be invited to the channel.
/// `replyCount` also needs `channels:history` (`groups:history` for private channels).
struct SlackClient {
    let token: String
    var session: URLSession = .shared
    var apiBase = URL(string: "https://slack.com/api/")!

    /// Where a posted message lives: Slack's channel ID (even when posted to
    /// a channel name) and the message timestamp, which `chat.delete` needs.
    struct PostedMessage: Codable, Hashable {
        let channel: String
        let ts: String
    }

    struct Attachment: Encodable, Equatable {
        let color: String
        let blocks: [Block]
    }

    /// A Block Kit block holding mrkdwn text: a `section` for the body, or
    /// a small grey `context` line (used for the "Sent from Burrow" footer).
    /// Optional fields are left out of the JSON, so one shape covers both.
    struct Block: Encodable, Equatable {
        struct Text: Encodable, Equatable {
            var type = "mrkdwn"
            let text: String
        }

        let type: String
        var text: Text?
        var elements: [Text]?

        static func section(_ mrkdwn: String) -> Block { Block(type: "section", text: Text(text: mrkdwn)) }
        static func context(_ mrkdwn: String) -> Block { Block(type: "context", elements: [Text(text: mrkdwn)]) }

        /// The block's text, whichever field holds it.
        var mrkdwn: String { text?.text ?? elements?.first?.text ?? "" }
    }

    /// `text` is the notification fallback when attachments are set.
    struct Message: Equatable {
        var text: String
        var attachments: [Attachment] = []
    }

    enum SlackError: LocalizedError {
        case http(Int)
        case api(String)

        var errorDescription: String? {
            switch self {
            case .http(let code): return "Slack returned HTTP \(code)."
            case .api(let code): return "Slack error: \(code)."
            }
        }
    }

    /// Renders a user (U…, W…) or user-group (S…) ID as a mention.
    static func mention(_ id: String) -> String {
        id.hasPrefix("S") ? "<!subteam^\(id)>" : "<@\(id)>"
    }

    /// Where the message landed; nil if Slack's reply didn't say (it was still posted).
    @discardableResult
    func post(_ message: Message, to channel: String) async throws -> PostedMessage? {
        struct Body: Encodable {
            let channel: String
            let text: String
            let attachments: [Attachment]?
        }
        struct Reply: Decodable {
            let channel: String?
            let ts: String?
        }
        let data = try await call("chat.postMessage", body: Body(
            channel: channel,
            text: message.text,
            attachments: message.attachments.isEmpty ? nil : message.attachments
        ))
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data),
              let channel = reply.channel, let ts = reply.ts
        else { return nil }
        return PostedMessage(channel: channel, ts: ts)
    }

    /// Deletes a message the bot posted earlier.
    func delete(_ posted: PostedMessage) async throws {
        _ = try await call("chat.delete", body: posted)
    }

    /// How many thread replies a message has (0 when it has no thread).
    func replyCount(of posted: PostedMessage) async throws -> Int {
        struct Reply: Decodable {
            struct Message: Decodable {
                let replyCount: Int?
                enum CodingKeys: String, CodingKey { case replyCount = "reply_count" }
            }
            let messages: [Message]?
        }
        let data = try await get("conversations.replies", query: [
            URLQueryItem(name: "channel", value: posted.channel),
            URLQueryItem(name: "ts", value: posted.ts),
            URLQueryItem(name: "limit", value: "1"),
        ])
        // The first message is the thread's parent: the one asked about.
        return try JSONDecoder().decode(Reply.self, from: data).messages?.first?.replyCount ?? 0
    }

    private struct Status: Decodable {
        let ok: Bool
        let error: String?
    }

    /// POSTs a JSON body to a Web API method; returns the reply once `ok`.
    private func call(_ method: String, body: some Encodable) async throws -> Data {
        var request = URLRequest(url: apiBase.appendingPathComponent(method), timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        return try await send(request)
    }

    /// GETs a read method (these take query parameters, not JSON).
    private func get(_ method: String, query: [URLQueryItem]) async throws -> Data {
        var components = URLComponents(url: apiBase.appendingPathComponent(method), resolvingAgainstBaseURL: false)!
        components.queryItems = query
        return try await send(URLRequest(url: components.url!, timeoutInterval: 15))
    }

    private func send(_ request: URLRequest) async throws -> Data {
        var request = request
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw SlackError.http(http.statusCode)
        }
        let status = try JSONDecoder().decode(Status.self, from: data)
        guard status.ok else { throw SlackError.api(status.error ?? "unknown") }
        return data
    }
}
