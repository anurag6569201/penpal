//
//  Outbox.swift
//  penpal
//
//  PEN-12 — offline queue and graceful retry.
//
//  Persisted to Application Support (`penpal_outbox.json`) rather than
//  `UserDefaults.standard` so multi-megabyte `.solveMath` PNGs never bloat or
//  stall `CFPreferences`.
//

import Foundation
import Network
import Combine

@MainActor
final class Outbox: ObservableObject {

    static let shared = Outbox()

    /// One piece of work waiting to be sent.
    struct Item: Codable, Identifiable {
        enum Kind: String, Codable {
            case chat          // a typed or handwritten message
            case solveMath     // a boxed problem (image)
        }

        let id: UUID
        let kind: Kind
        let createdAt: Date
        /// Message text for `.chat`; base64 PNG for `.solveMath`.
        let payload: String
        let capability: String
        let mood: String
        let customMood: String
        let mathDetail: String
        var noteID: UUID?
        var conversationId: String?
        var attempts: Int

        init(kind: Kind,
             payload: String,
             capability: String,
             mood: String,
             customMood: String,
             mathDetail: String,
             noteID: UUID? = nil,
             conversationId: String? = nil) {
            self.id = UUID()
            self.kind = kind
            self.createdAt = Date()
            self.payload = payload
            self.capability = capability
            self.mood = mood
            self.customMood = customMood
            self.mathDetail = mathDetail
            self.noteID = noteID
            self.conversationId = conversationId
            self.attempts = 0
        }
    }

    /// Give up after this many tries — roughly 1s, 2s, 4s, 8s, 16s of backoff.
    private static let maxAttempts = 5

    @Published private(set) var pending: [Item] = []
    @Published private(set) var isOnline = true

    /// Called with the reply text when a queued item finally succeeds, so the
    /// page can write it. Set by MagicPaperView.
    var onReply: ((Item, String) -> Void)?
    var onGaveUp: ((Item) -> Void)?

    private let monitor = NWPathMonitor()
    private var isDraining = false
    private let legacyStoreKey = "penpal.outbox.v1"
    private let saver = DebouncedSaver(delay: 0.25)

    private static var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: base,
                                                 withIntermediateDirectories: true)
        return base.appendingPathComponent("penpal_outbox.json")
    }

    private init() {
        load()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            Task { @MainActor in
                let online = path.status == .satisfied
                let cameBack = online && !self.isOnline
                self.isOnline = online
                if cameBack { self.drain() }
            }
        }
        monitor.start(queue: DispatchQueue(label: "penpal.outbox.network"))
    }

    var hasPending: Bool { !pending.isEmpty }

    // MARK: - Queueing

    /// Keeps work that failed because we were offline. Returns false when the
    /// failure wasn't a connectivity problem.
    @discardableResult
    func enqueueIfOffline(_ item: Item, error: Error) -> Bool {
        guard PenpalError.isOffline(error) else { return false }
        var tagged = item
        if tagged.noteID == nil {
            tagged.noteID = NotesStore.shared.selectedNoteID
        }
        if tagged.conversationId == nil {
            tagged.conversationId = ConversationStore.shared.conversationId
        }
        enqueue(tagged)
        return true
    }

    func enqueue(_ item: Item) {
        pending.append(item)
        if pending.count > 20 { pending.removeFirst(pending.count - 20) }
        persist()
        // If `NWPathMonitor` still considers the path satisfied (e.g. a dropped
        // TCP socket or transient host reachability hiccup), schedule a retry
        // drain so the item doesn't stall forever waiting for a path transition.
        if isOnline, !isDraining {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(2))
                self?.drain()
            }
        }
    }

    func clear() {
        pending.removeAll()
        persist()
    }

    // MARK: - Draining

    /// Try everything waiting, oldest first, one at a time.
    func drain(settings: HandwritingSettings? = nil) {
        let settings = settings ?? .shared
        guard !isDraining, isOnline, !pending.isEmpty, settings.isCloudAIAuthorized else { return }
        isDraining = true

        Task { @MainActor in
            defer { isDraining = false }

            while let item = pending.first, isOnline, settings.isCloudAIAuthorized {
                do {
                    let reply = try await send(item, settings: settings)
                    pending.removeAll { $0.id == item.id }
                    persist()
                    onReply?(item, reply)
                    // Give the handwriting renderer breathing room if a second
                    // queued item is waiting right behind this one.
                    if !pending.isEmpty {
                        try? await Task.sleep(for: .seconds(1.2))
                    }
                } catch {
                    guard let idx = pending.firstIndex(where: { $0.id == item.id }) else {
                        continue
                    }
                    var updated = pending[idx]
                    updated.attempts += 1

                    if !PenpalError.isTransient(error)
                        || updated.attempts >= Self.maxAttempts {
                        pending.remove(at: idx)
                        persist()
                        onGaveUp?(updated)
                        continue
                    }

                    pending[idx] = updated
                    persist()
                    let delay = pow(2.0, Double(updated.attempts - 1))
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
            }
        }
    }

    private func send(_ item: Item,
                      settings: HandwritingSettings) async throws -> String {
        let store = ConversationStore.shared
        let convID = item.conversationId ?? store.conversationId
        switch item.kind {
        case .chat:
            let reply = try await PenpalAPI.chat(
                message: item.payload,
                conversationId: convID,
                history: store.historyForAPI(),
                baseURL: settings.apiBaseURL,
                capability: item.capability,
                mood: item.mood,
                customMood: item.customMood,
                mathDetail: item.mathDetail)
            store.append(role: "user", content: item.payload)
            store.append(role: "assistant", content: reply)
            return reply

        case .solveMath:
            guard let data = Data(base64Encoded: item.payload) else {
                throw PenpalAPI.APIError.emptyReply
            }
            let reply = try await PenpalAPI.solveMathImage(
                pngData: data,
                history: store.historyForAPI(),
                baseURL: settings.apiBaseURL,
                mathDetail: item.mathDetail)
            store.append(role: "user", content: "[handwritten problem]")
            store.append(role: "assistant", content: reply)
            return reply
        }
    }

    // MARK: - Persistence

    private func persist() {
        let snapshot = pending
        let url = Self.fileURL
        saver.schedule {
            DebouncedSaver.write(snapshot, to: url, label: "Outbox")
        }
    }

    private func load() {
        let cutoff = Date().addingTimeInterval(-86_400)
        if let data = try? Data(contentsOf: Self.fileURL),
           let decoded = try? JSONDecoder().decode([Item].self, from: data) {
            pending = decoded.filter { $0.createdAt > cutoff }
            if pending.count != decoded.count { persist() }
            return
        }
        // One-time migration off UserDefaults.
        if let legacy = UserDefaults.standard.data(forKey: legacyStoreKey),
           let decoded = try? JSONDecoder().decode([Item].self, from: legacy) {
            pending = decoded.filter { $0.createdAt > cutoff }
            if let encoded = try? JSONEncoder().encode(pending),
               (try? encoded.write(to: Self.fileURL, options: .atomic)) != nil {
                UserDefaults.standard.removeObject(forKey: legacyStoreKey)
            }
        }
    }
}
