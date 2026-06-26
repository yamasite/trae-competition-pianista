import Foundation
import UIKit

/// VLM 一次推理返回的、归一化图像坐标系下的几何信息（原点左上，0~1）。
struct VLMKeyboardObservation {
    /// 键盘表面四角，顺序：左上、右上、右下、左下
    let corners: [CGPoint]
    /// 中央 C（C4）位置，若 VLM 无法定位则为 nil
    let centerC: CGPoint?
    /// 可见白键数
    let whiteKeyCount: Int
}

/// 校准器协议——任何 VLM 厂商都能实现一个。
protocol VisionCalibrator: Sendable {
    func detectKeyboard(in image: UIImage) async throws -> VLMKeyboardObservation
}

enum VisionCalibratorError: LocalizedError {
    case imageEncodingFailed
    case networkFailed(Int)
    case responseParsingFailed(String)
    case keyboardNotFound

    var errorDescription: String? {
        switch self {
        case .imageEncodingFailed: return "图片编码失败"
        case .networkFailed(let code): return "网络错误（\(code)）"
        case .responseParsingFailed(let raw): return "解析失败：\(raw.prefix(80))"
        case .keyboardNotFound: return "未在画面中找到钢琴键盘，请调整角度后重试"
        }
    }
}

// MARK: - 火山方舟（Ark）默认实现，OpenAI 兼容协议

final class OpenAICompatibleCalibrator: VisionCalibrator {

    let endpoint: URL
    let model: String
    let apiKey: String

    /// 默认指向火山方舟（Ark）的 OpenAI 兼容端点。
    /// - apiKey 用方舟控制台的 API Key
    /// - model 用方舟控制台创建的"推理接入点"ID（形如 `ep-2025xxxx-xxxxx`），
    ///   或直接填豆包视觉模型 ID（如 `doubao-seed-2-1-pro-260628`）
    init(endpoint: URL = URL(string: "https://ark.cn-beijing.volces.com/api/v3/chat/completions")!,
         model: String = ProcessInfo.processInfo.environment["PIANISTA_VLM_MODEL"]
                       ?? "doubao-seed-2-1-pro-260628",
         apiKey: String) {
        self.endpoint = endpoint
        self.model = model
        self.apiKey = apiKey
    }

    func detectKeyboard(in image: UIImage) async throws -> VLMKeyboardObservation {
        guard let downscaled = image.downscaled(toMaxDimension: 1024),
              let jpeg = downscaled.jpegData(compressionQuality: 0.75) else {
            throw VisionCalibratorError.imageEncodingFailed
        }
        let dataURL = "data:image/jpeg;base64,\(jpeg.base64EncodedString())"

        let prompt = """
        你正在帮助一个 AR 钢琴学习 App 识别画面中的钢琴键盘。
        请仅返回严格的 JSON 对象（不要任何额外文字、不要 Markdown 代码块包装），结构如下：
        {
          "found": true | false,
          "corners": [[x,y],[x,y],[x,y],[x,y]],
          "white_key_count": 整数,
          "middle_c": [x,y] | null
        }
        要求：
        - corners 顺序：左上、右上、右下、左下（沿键盘平面的四角）
        - 所有坐标使用归一化图像坐标（原点左上，x 向右、y 向下，范围 0~1）
        - white_key_count 是画面中可见的白键数
        - middle_c 是中央 C（C4）的中心位置；若不确定请返回 null
        - 若画面中没有可识别的钢琴键盘，found 设为 false，其它字段可为 null
        """

        let body: [String: Any] = [
            "model": model,
            "temperature": 0,
            "max_tokens": 400,
            "messages": [[
                "role": "user",
                "content": [
                    ["type": "text", "text": prompt],
                    ["type": "image_url", "image_url": ["url": dataURL]]
                ]
            ]]
        ]

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = 20

        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw VisionCalibratorError.networkFailed(http.statusCode)
        }

        let raw = String(data: data, encoding: .utf8) ?? ""
        let content = try Self.extractAssistantContent(from: data, raw: raw)
        let payload = try Self.parseJSONPayload(content)
        return try Self.makeObservation(from: payload)
    }

    // MARK: - 响应解析

    private struct ChatResponse: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable { let content: String }
            let message: Message
        }
        let choices: [Choice]
    }

    private struct VLMPayload: Decodable {
        let found: Bool?
        let corners: [[Double]]?
        let white_key_count: Int?
        let middle_c: [Double]?
    }

    private static func extractAssistantContent(from data: Data, raw: String) throws -> String {
        guard let decoded = try? JSONDecoder().decode(ChatResponse.self, from: data),
              let content = decoded.choices.first?.message.content else {
            throw VisionCalibratorError.responseParsingFailed(raw)
        }
        return content
    }

    private static func parseJSONPayload(_ content: String) throws -> VLMPayload {
        let cleaned = stripCodeFences(content).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = cleaned.data(using: .utf8),
              let payload = try? JSONDecoder().decode(VLMPayload.self, from: data) else {
            throw VisionCalibratorError.responseParsingFailed(content)
        }
        return payload
    }

    private static func makeObservation(from payload: VLMPayload) throws -> VLMKeyboardObservation {
        guard payload.found == true,
              let corners = payload.corners, corners.count == 4 else {
            throw VisionCalibratorError.keyboardNotFound
        }
        let mapped = corners.compactMap { pair -> CGPoint? in
            guard pair.count == 2 else { return nil }
            return CGPoint(x: pair[0], y: pair[1])
        }
        guard mapped.count == 4 else { throw VisionCalibratorError.keyboardNotFound }

        let middleC: CGPoint? = payload.middle_c.flatMap { pair in
            pair.count == 2 ? CGPoint(x: pair[0], y: pair[1]) : nil
        }

        return VLMKeyboardObservation(
            corners: mapped,
            centerC: middleC,
            whiteKeyCount: payload.white_key_count ?? 14
        )
    }

    private static func stripCodeFences(_ text: String) -> String {
        var s = text
        if s.hasPrefix("```") {
            if let firstNewline = s.firstIndex(of: "\n") {
                s = String(s[s.index(after: firstNewline)...])
            }
            if s.hasSuffix("```") {
                s = String(s.dropLast(3))
            }
        }
        return s
    }
}

// MARK: - UIImage 等比缩放

private extension UIImage {
    func downscaled(toMaxDimension maxDim: CGFloat) -> UIImage? {
        let longest = max(size.width, size.height)
        guard longest > maxDim else { return self }
        let scale = maxDim / longest
        let newSize = CGSize(width: size.width * scale, height: size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: newSize)
        return renderer.image { _ in
            draw(in: CGRect(origin: .zero, size: newSize))
        }
    }
}
