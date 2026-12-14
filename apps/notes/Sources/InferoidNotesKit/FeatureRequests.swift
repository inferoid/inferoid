import Foundation
import SwiftUI

struct FeatureRequestItem: Identifiable, Codable, Equatable {
    let id: String
    let title: String
    let description: String
    let kind: String          // "feature" | "improvement"
    let author: String
    var votes: Int
    var comments: Int
    let created_at: String
    var voted: Bool
}

@MainActor
final class FeatureRequestStore: ObservableObject {
    static let shared = FeatureRequestStore()
    static let baseURL = "https://inferoid.com/v1/features"

    @Published var items: [FeatureRequestItem] = []
    @Published var loading = false
    @Published var errorText: String?

    let memberID: String = {
        let key = "featureRequests.memberID"
        if let saved = UserDefaults.standard.string(forKey: key), !saved.isEmpty {
            return saved
        }
        let fresh = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(6)).uppercased()
        UserDefaults.standard.set(fresh, forKey: key)
        return fresh
    }()

    var authorLabel: String { "Member \(memberID)" }

    func load() async {
        loading = true
        errorText = nil
        defer { loading = false }
        guard let url = URL(string: "\(Self.baseURL)?member=\(memberID)") else { return }
        do {
            let (data, resp) = try await URLSession.shared.data(from: url)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
                throw URLError(.badServerResponse)
            }
            struct Payload: Decodable { let items: [FeatureRequestItem] }
            let decoded = try JSONDecoder().decode(Payload.self, from: data)
            items = decoded.items
        } catch {
            if items.isEmpty { items = Self.fallbackItems }
            errorText = "Offline — showing starter list. Votes will sync once connected."
        }
    }

    func toggleVote(_ item: FeatureRequestItem) async {
        if let idx = items.firstIndex(where: { $0.id == item.id }) {
            items[idx].voted.toggle()
            items[idx].votes += items[idx].voted ? 1 : -1
        }
        guard let url = URL(string: "\(Self.baseURL)/vote") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: String] = ["id": item.id, "member": memberID]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            struct VoteRes: Decodable { let id: String; let votes: Int; let voted: Bool }
            let res = try JSONDecoder().decode(VoteRes.self, from: data)
            if let idx = items.firstIndex(where: { $0.id == res.id }) {
                items[idx].votes = res.votes
                items[idx].voted = res.voted
            }
        } catch {
            errorText = "Couldn't save your vote right now. Try again shortly."
        }
    }

    func submit(title: String, description: String, kind: String) async -> Bool {
        guard let url = URL(string: Self.baseURL) else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: String] = [
            "title": title.trimmingCharacters(in: .whitespacesAndNewlines),
            "description": description.trimmingCharacters(in: .whitespacesAndNewlines),
            "kind": kind,
            "member": memberID,
            "author": authorLabel,
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            struct CreateRes: Decodable { let item: FeatureRequestItem }
            let res = try JSONDecoder().decode(CreateRes.self, from: data)
            items.insert(res.item, at: 0)
            errorText = nil
            return true
        } catch {
            errorText = "Couldn't send your request right now. Check your connection and try again."
            return false
        }
    }

    private static let fallbackItems: [FeatureRequestItem] = [
        .init(id: "x-feed", title: "X feed for your projects", description: "Attach keywords or @handles to a project and pull relevant recent X posts into your private Brain (opt-in, your own read-only session).", kind: "feature", author: "Inferoid Team", votes: 0, comments: 0, created_at: "2026-12-14T00:00:00Z", voted: false),
        .init(id: "social", title: "Social (find like-minded people)", description: "Let your local agent connect you with people who share your interests or projects without exposing your private notes.", kind: "feature", author: "Inferoid Team", votes: 0, comments: 0, created_at: "2026-12-14T00:00:00Z", voted: false),
        .init(id: "browser-ext", title: "Browser extension", description: "One-click save any article, post, or YouTube video straight into your Library and Brain.", kind: "feature", author: "Inferoid Team", votes: 0, comments: 0, created_at: "2026-12-14T00:00:00Z", voted: false),
        .init(id: "music-mix", title: "Music mix & taste picks", description: "Personalized playlists and track discovery based on songs, vibes, and artists you mention or save.", kind: "feature", author: "Inferoid Team", votes: 0, comments: 0, created_at: "2026-12-14T00:00:00Z", voted: false),
        .init(id: "imp-brain-tone", title: "Smarter Brain tone & web search routing", description: "Answer general knowledge and strategy naturally; only search the web for current or uncertain facts.", kind: "improvement", author: "Inferoid Team", votes: 0, comments: 0, created_at: "2026-12-14T00:00:00Z", voted: false),
    ]
}

struct FeatureRequestsView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case top = "Top voted"
        case newest = "Newest"
        case improvements = "Improvements"
        var id: String { rawValue }
    }

    @ObservedObject private var store = FeatureRequestStore.shared
    @State private var tab: Tab = .top
    @State private var search = ""
    @State private var showingNew = false

    private var filtered: [FeatureRequestItem] {
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var list = store.items.filter { item in
            if tab == .improvements && item.kind != "improvement" { return false }
            if q.isEmpty { return true }
            return item.title.lowercased().contains(q) || item.description.lowercased().contains(q)
        }
        switch tab {
        case .top, .improvements:
            list.sort { ($0.votes, $0.created_at) > ($1.votes, $1.created_at) }
        case .newest:
            list.sort { $0.created_at > $1.created_at }
        }
        return list
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Feature Requests").font(.title2.bold())
                    Text("Vote on what we build next. Only your vote or suggestion leaves this Mac.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    showingNew = true
                } label: {
                    Label("New", systemImage: "plus")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 12).padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .clipShape(Capsule())
            }

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search requests", text: $search)
                    .textFieldStyle(.plain)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))

            Picker("Sort", selection: $tab) {
                ForEach(Tab.allCases) { t in
                    Text(t.rawValue).tag(t)
                }
            }
            .pickerStyle(.segmented)

            if let errorText = store.errorText {
                Text(errorText).font(.caption).foregroundStyle(.secondary)
            }

            if store.loading && store.items.isEmpty {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(filtered) { item in
                            FeatureRequestCard(item: item) {
                                Task { await store.toggleVote(item) }
                            }
                        }
                        if filtered.isEmpty {
                            Text("No matching requests.")
                                .font(.subheadline).foregroundStyle(.secondary)
                                .padding(.vertical, 32)
                        }
                    }
                    .padding(.bottom, 16)
                }
            }
        }
        .padding(20)
        .frame(maxWidth: 780, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .center)
        .task { await store.load() }
        .sheet(isPresented: $showingNew) {
            NewFeatureRequestSheet { title, desc, kind in
                let ok = await store.submit(title: title, description: desc, kind: kind)
                if ok { showingNew = false }
                return ok
            }
        }
    }
}

private struct FeatureRequestCard: View {
    let item: FeatureRequestItem
    let onVote: () -> Void

    private var shortDate: String {
        let iso = ISO8601DateFormatter()
        if let date = iso.date(from: item.created_at) {
            let f = DateFormatter()
            f.dateStyle = .medium
            f.timeStyle = .none
            return f.string(from: date)
        }
        return String(item.created_at.prefix(10))
    }

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(item.title).font(.headline)
                    if item.kind == "improvement" {
                        Text("Improvement")
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.15), in: Capsule())
                    }
                }
                if !item.description.isEmpty {
                    Text(item.description)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                HStack(spacing: 12) {
                    Text(item.author)
                    Label("\(item.comments)", systemImage: "bubble.left")
                    Text(shortDate)
                }
                .font(.caption)
                .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 8)
            Button(action: onVote) {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.up").font(.caption.bold())
                    Text("\(item.votes)").font(.subheadline.monospacedDigit().weight(.semibold))
                }
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(item.voted ? Color.accentColor : Color.primary.opacity(0.08), in: Capsule())
                .foregroundStyle(item.voted ? Color.white : Color.primary)
            }
            .buttonStyle(.plain)
        }
        .padding(14)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.08), lineWidth: 1))
    }
}

private struct NewFeatureRequestSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var description = ""
    @State private var kind = "feature"
    @State private var submitting = false
    let onSubmit: (String, String, String) async -> Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Suggest a feature").font(.title3.bold())
            Picker("Type", selection: $kind) {
                Text("New feature").tag("feature")
                Text("Improvement").tag("improvement")
            }
            .pickerStyle(.segmented)
            TextField("Short title (e.g. X feed for projects)", text: $title)
                .textFieldStyle(.roundedBorder)
            TextField("Why would this help you? (optional)", text: $description, axis: .vertical)
                .lineLimit(3...6)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button(submitting ? "Sending…" : "Submit") {
                    submitting = true
                    Task {
                        _ = await onSubmit(title, description, kind)
                        submitting = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(submitting || title.trimmingCharacters(in: .whitespacesAndNewlines).count < 3)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}
