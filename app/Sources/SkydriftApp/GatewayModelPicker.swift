import SkydriftClient
import SwiftUI

struct GatewayModelPicker: View {
    static let presets = [
        "zai/glm-5.3",
        "zai/glm-5.3-flash",
        "moonshotai/kimi-k3",
        "moonshotai/kimi-k3.1-pro",
        "deepseek/deepseek-v4.1-flash",
        "deepseek/deepseek-v4.1-flash-1017",
        "deepseek/deepseek-v4.1-flash-1214",
        "amazon/ergo-1.0",
    ]

    static func matching(_ query: String) -> [String] {
        let terms = query.split(whereSeparator: \.isWhitespace)
        return presets.filter { model in
            terms.allSatisfy { model.localizedCaseInsensitiveContains(String($0)) }
        }
    }

    @Binding var selection: String
    var connectDisclosure: String?
    @State private var isOpen = false
    @State private var query = ""

    private var customID: String? {
        let id = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = id.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty }),
              !id.contains(where: \.isWhitespace),
              !Self.presets.contains(where: { $0.caseInsensitiveCompare(id) == .orderedSame }) else { return nil }
        return id
    }

    var body: some View {
        Button {
            query = ""
            isOpen = true
        } label: {
            HStack(spacing: Sky.Space.s) {
                Text(selection).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(Sky.ink2)
            }
        }
        .buttonStyle(SkyButton())
        .accessibilityLabel("Gateway model")
        .accessibilityValue(selection)
        .popover(isPresented: $isOpen, arrowEdge: .bottom) {
            let matches = Self.matching(query)
            VStack(alignment: .leading, spacing: Sky.Space.s) {
                TextField("Search models or enter a model ID", text: $query)
                    .focused($searchFocused)

                    .skyField()
                    .defaultFocus($searchFocused, true)
                    .onSubmit {
                        if let model = matches.count == 1 ? matches.first : customID {
                            choose(model)
                        }
                    }
                if matches.isEmpty && customID == nil {
                    Text("No matching models")
                        .font(Sky.body)
                        .foregroundStyle(Sky.ink2)
                        .padding(.vertical, Sky.Space.s)
                }
                if let connectDisclosure {
                    Text(connectDisclosure)
                        .font(Sky.small)
                        .foregroundStyle(Sky.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(matches, id: \.self) { model in
                    Button {
                        choose(model)
                    } label: {
                        HStack {
                            Text(model)
                            Spacer()
                            if model == selection { Image(systemName: "checkmark").accessibilityHidden(true) }
                        }
                    }
                    .buttonStyle(SkyButton())
                    .accessibilityLabel(connectDisclosure == nil ? model : "Connect \(model)")
                    .accessibilityAddTraits(model == selection ? .isSelected : [])
                }
                if let customID {
                    Button(connectDisclosure == nil ? "Use \(customID)" : "Connect \(customID)") { choose(customID) }
                        .buttonStyle(SkyButton())
                }
            }
            .padding(Sky.Space.m)
            .frame(width: 340)
        }
    }

    @FocusState private var searchFocused: Bool

    private func choose(_ model: String) {
        selection = model
        isOpen = false
    }
}
