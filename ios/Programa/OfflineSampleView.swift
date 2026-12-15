import SwiftUI

struct OfflineSampleView: View {
    let exit: () -> Void
    @State private var workspaces = SampleWorkspace.examples

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach($workspaces) { $workspace in
                        NavigationLink {
                            SampleConversation(workspace: $workspace)
                                .navigationTitle(workspace.title)
                                .navigationSubtitle(String(localized: "sample.title", defaultValue: "Offline Sample"))
                                .navigationBarTitleDisplayMode(.inline)
                                .toolbar { exitButton }
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(workspace.title).font(.headline)
                                if let choice = workspace.selection {
                                    Label(String(localized: "global.resolved", defaultValue: "Resolved"), systemImage: "checkmark.circle")
                                    Text(choice.response.text).foregroundStyle(.secondary)
                                } else {
                                    Label(String(localized: "workspaces.needsInput", defaultValue: "Needs Input"), systemImage: "questionmark.bubble")
                                    Text(workspace.question.text)
                                }
                            }
                            .font(.subheadline)
                            .padding(.vertical, 4)
                            .accessibilityElement(children: .combine)
                        }
                    }
                } header: {
                    Text(String(localized: "global.workspaces", defaultValue: "Workspaces"))
                } footer: {
                    Text(String(localized: "sample.local", defaultValue: "These conversations stay on this iPhone until you exit the sample."))
                }
            }
            .navigationTitle(String(localized: "sample.title", defaultValue: "Offline Sample"))
            .toolbar { exitButton }
        }
    }

    private var exitButton: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button(String(localized: "sample.exit", defaultValue: "Exit Sample"), action: exit)
        }
    }
}

private struct SampleConversation: View {
    @Binding var workspace: SampleWorkspace

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    SampleMessageRow(message: workspace.request)
                    SampleMessageRow(message: workspace.question)
                    if let choice = workspace.selection {
                        SampleMessageRow(message: choice.answer)
                        SampleMessageRow(message: choice.response)
                            .id(choice.id)
                        Button(String(localized: "sample.retry", defaultValue: "Try Another Answer")) {
                            workspace.selection = nil
                        }
                        .frame(maxWidth: .infinity, minHeight: 44)
                    } else {
                        ForEach(workspace.choices) { choice in
                            Button {
                                workspace.selection = choice
                            } label: {
                                Text(choice.answer.text)
                                    .frame(maxWidth: .infinity, minHeight: 44)
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }
                .padding()
            }
            .onChange(of: workspace.selection?.id) { _, id in
                if let id { reader.scrollTo(id, anchor: .bottom) }
            }
        }
    }
}

private struct SampleMessageRow: View {
    let message: MobileChatMessage

    var body: some View {
        switch message.role {
        case .user:
            Text(verbatim: message.text)
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(Color.accentColor, in: MessageBubble(fromOwner: true, tail: true))
                .padding(.leading, 56)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityLabel(Text(verbatim: "\(message.role.label): \(message.text)"))
        case .assistant:
            Text(verbatim: message.text)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(.fill.tertiary, in: MessageBubble(fromOwner: false, tail: true))
                .padding(.trailing, 40)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel(Text(verbatim: "\(message.role.label): \(message.text)"))
        case .system:
            Text(verbatim: message.text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 32)
                .padding(.vertical, 6)
        }
    }
}

private extension MobileChatRole {
    var label: String {
        switch self {
        case .user: String(localized: "thread.role.user", defaultValue: "You")
        case .assistant: String(localized: "thread.role.agent", defaultValue: "Agent")
        case .system: String(localized: "thread.role.programa", defaultValue: "Programa")
        }
    }
}

private struct SampleWorkspace: Identifiable {
    struct Choice: Identifiable {
        let answer: MobileChatMessage
        let response: MobileChatMessage
        var id: UUID { answer.id }

        init(_ answer: String, response: String) {
            self.answer = MobileChatMessage(id: UUID(), role: .user, text: answer, createdAt: .now)
            self.response = MobileChatMessage(id: UUID(), role: .assistant, text: response, createdAt: .now)
        }
    }

    let title: String
    let request: MobileChatMessage
    let question: MobileChatMessage
    let choices: [Choice]
    var selection: Choice?
    var id: UUID { request.id }

    init(title: String, request: String, question: String, choices: [Choice]) {
        self.title = title
        self.request = MobileChatMessage(id: UUID(), role: .user, text: request, createdAt: .now)
        self.question = MobileChatMessage(id: UUID(), role: .assistant, text: question, createdAt: .now)
        self.choices = choices
    }

    static var examples: [SampleWorkspace] {
        [
            SampleWorkspace(
                title: String(localized: "sample.trail.title", defaultValue: "Trail Guide"),
                request: String(localized: "sample.trail.request", defaultValue: "Make the trail list easier to browse before a hike."),
                question: String(localized: "sample.trail.question", defaultValue: "Each trail now shows its length and elevation gain. How should I sort the list?"),
                choices: [
                    Choice(
                        String(localized: "sample.trail.nearby", defaultValue: "Nearest first"),
                        response: String(localized: "sample.trail.nearbyReply", defaultValue: "Pine Ridge is first. It starts 2 km from the visitor center.")
                    ),
                    Choice(
                        String(localized: "sample.trail.shortest", defaultValue: "Shortest first"),
                        response: String(localized: "sample.trail.shortestReply", defaultValue: "Lake Loop is first. The full circuit is 1.4 km.")
                    )
                ]
            ),
            SampleWorkspace(
                title: String(localized: "sample.notes.title", defaultValue: "Field Notes"),
                request: String(localized: "sample.notes.request", defaultValue: "Add a way to find my sketches from last summer."),
                question: String(localized: "sample.notes.question", defaultValue: "I added a date filter. Should the results show thumbnails or a list of titles?"),
                choices: [
                    Choice(
                        String(localized: "sample.notes.thumbnails", defaultValue: "Show thumbnails"),
                        response: String(localized: "sample.notes.thumbnailsReply", defaultValue: "The gallery now shows a preview of each sketch with its date underneath.")
                    ),
                    Choice(
                        String(localized: "sample.notes.titles", defaultValue: "List titles"),
                        response: String(localized: "sample.notes.titlesReply", defaultValue: "Each row now shows the sketch title and date. Tap a title to open the drawing.")
                    )
                ]
            )
        ]
    }
}
