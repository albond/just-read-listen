import ReaderCore
import SwiftUI

/// "Replace text": the book's rules for words, in two lists. Rules for the book change the text on the page and
/// what is read aloud; rules for speech change only what the voice says.
struct ReplaceSheet: View {
    let model: ReaderModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage("reader.replaceTab") private var scope = TextReplacement.Scope.book
    @State private var find = ""
    @State private var replace = ""
    @FocusState private var focused: Field?

    private enum Field { case find, replace }

    private var all: [TextReplacement] { model.book?.replacements ?? [] }
    private var rules: [TextReplacement] { all.filter { $0.scope == scope } }

    var body: some View {
        NavigationStack {
            // A grouped form, as every sheet is on iPhone, iPad and the Mac (a Mac list would be one plain column).
            Form {
                Section {
                    Picker("Where", selection: $scope) {
                        Text("In the book").tag(TextReplacement.Scope.book)
                        Text("For speech only").tag(TextReplacement.Scope.speech)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                }
                Section {
                    if rules.isEmpty {
                        Text("No rules yet").foregroundStyle(.secondary)
                    }
                    ForEach(rules) { rule in
                        Toggle(isOn: Binding(get: { rule.enabled }, set: { on in change(rule.id) { $0.enabled = on } })) {
                            Text(rule.replace.isEmpty ? "\(rule.find) → nothing" : "\(rule.find) → \(rule.replace)")
                                .lineLimit(2)
                        }
                        .swipeActions { Button("Delete", systemImage: "trash", role: .destructive) { remove(rule.id) } }
                        .contextMenu { Button("Delete", systemImage: "trash", role: .destructive) { remove(rule.id) } }
                    }
                    HStack(spacing: 8) {
                        TextField("Find", text: $find, prompt: Text("Find"))
                            .focused($focused, equals: .find)
                            .submitLabel(.next)
                            .onSubmit { focused = .replace }
                        TextField("Replace with", text: $replace, prompt: Text("Replace with"))
                            .focused($focused, equals: .replace)
                            .submitLabel(.done)
                            .onSubmit(add)
                        Button("Add rule", systemImage: "plus.circle.fill", action: add)
                            .labelStyle(.iconOnly)
                            .font(.title2)
                            .buttonStyle(.borderless)
                            .disabled(find.isEmpty)
                    }
                    // The words as placeholders inside the fields on every device: a Mac form would set them beside.
                    .labelsHidden()
                    .autocorrectionDisabled()
                    #if os(iOS) || os(visionOS)
                    .textInputAutocapitalization(.never)
                    #endif
                } footer: {
                    Text(scope == .book
                         ? "Changes the words as the page shows them and as they are read aloud. The book's file is not changed."
                         : "Changes only what the voice says: a name it reads wrong can be written the way it sounds.")
                }
            }
            .formStyle(.grouped)
            .sheetWidth()
            .sheetTitle("Replace text")
            #if os(iOS) || os(visionOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.sheetBarButton(confirms: true) } }
        }
        .presentationDetents([.medium, .large])
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 420)
        #endif
    }

    private func add() {
        guard !find.isEmpty else { return }
        var list = all
        // The same words in the same list are written over, not added twice.
        if let index = list.firstIndex(where: { $0.scope == scope && $0.find == find }) {
            list[index].replace = replace
            list[index].enabled = true
        } else {
            list.append(TextReplacement(find: find, replace: replace, scope: scope))
        }
        model.setReplacements(list)
        find = ""
        replace = ""
        focused = .find
    }

    private func change(_ id: UUID, _ update: (inout TextReplacement) -> Void) {
        var list = all
        guard let index = list.firstIndex(where: { $0.id == id }) else { return }
        update(&list[index])
        model.setReplacements(list)
    }

    private func remove(_ id: UUID) {
        model.setReplacements(all.filter { $0.id != id })
    }
}
