import Foundation

/// Public release links supplied by the build configuration.
enum PenpalLegalLinks {
    static var privacyPolicyURL: URL? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "PENPAL_PRIVACY_POLICY_URL") as? String,
              let url = URL(string: raw), url.scheme == "https", url.host != nil else {
            return nil
        }
        return url
    }

    static var supportEmail: String? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "PENPAL_SUPPORT_EMAIL") as? String else {
            return nil
        }
        let email = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard email.contains("@"), !email.contains(where: { $0.isWhitespace }),
              !email.contains("$(") else { return nil }
        return email
    }

    static func supportURL(subject: String, body: String = "") -> URL? {
        guard let supportEmail else { return nil }
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = supportEmail
        components.queryItems = [URLQueryItem(name: "subject", value: subject)]
        if !body.isEmpty {
            components.queryItems?.append(URLQueryItem(name: "body", value: body))
        }
        return components.url
    }
}
