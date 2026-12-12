import SwiftUI

struct PrivacyPolicyView: View {
    private struct Topic: Decodable {
        let title: String
        let body: String
    }

    private static let topics: [Topic] = {
        guard let url = Bundle.main.url(forResource: "PrivacyPolicy", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let topics = try? JSONDecoder().decode([Topic].self, from: data) else { return [] }
        return topics
    }()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if Self.topics.isEmpty {
                    Text("The privacy policy could not be opened. Please contact SideExtend support.")
                }
                ForEach(Self.topics, id: \.title) { topic in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(topic.title).font(.headline).accessibilityAddTraits(.isHeader)
                        Text(topic.body)
                    }
                }
                Link(destination: URL(string: "https://sideextend.com/support/")!) {
                    Label("SideExtend support", systemImage: "arrow.up.right.square")
                        .foregroundStyle(Color.accentColor).frame(minHeight: 44)
                }
            }
            .frame(maxWidth: 640, alignment: .leading)
            .padding()
            .textSelection(.enabled)
        }
        .foregroundStyle(.primary)
        .frame(maxWidth: .infinity)
        .background(Color(uiColor: .systemBackground))
        .navigationTitle("Privacy Policy")
        .navigationBarTitleDisplayMode(.inline)
    }
}
