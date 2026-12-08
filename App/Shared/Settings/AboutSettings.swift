import SwiftUI

/// Settings, About: the version, the promise, where the code lives and the open source notices.
struct AboutSettings: View {
    private static let source = URL(string: "https://github.com/albond/just-read-listen")!
    private static let issues = URL(string: "https://github.com/albond/just-read-listen/issues")!
    private static let contract = URL(string: "https://github.com/albond/just-read-listen/blob/master/docs/open-tts-contract.md")!

    private var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? ""
        let build = info?["CFBundleVersion"] as? String ?? ""
        return build.isEmpty ? String(localized: "Version \(short)") : String(localized: "Version \(short) (\(build))")
    }

    var body: some View {
        Form {
            Section {
                VStack(spacing: 4) {
                    Text("Just Read & Listen").font(.title2.weight(.semibold))
                    Text(version).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .accessibilityElement(children: .combine)
            }
            Section {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Free, with no ads, accounts or tracking")
                    Text("There is no server of ours. Your books and keys stay with you.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
            Section {
                LabeledContent {
                    Link("Open on GitHub", destination: Self.source)
                } label: {
                    Text("Source code")
                    Text("github.com/albond/just-read-listen")
                }
                LabeledContent {
                    Link("Open", destination: Self.issues)
                } label: {
                    Text("Report a problem")
                    Text("GitHub Issues")
                }
                LabeledContent {
                    Link("Read the spec", destination: Self.contract)
                } label: {
                    Text("Open TTS Contract")
                    Text("Connect your own voice server")
                }
                NavigationLink {
                    LicensesView()
                } label: {
                    LabeledContent("Licenses", value: String(localized: "Open source notices"))
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("About")
    }
}

/// The open source parts built into the app, with their licences.
struct LicensesView: View {
    private struct Component: Identifiable {
        let name: String
        let license: String
        let use: LocalizedStringKey
        let url: URL
        /// Code translated into the app rather than linked: its notice and licence have a page of their own.
        var translated = false
        var id: String { name }
    }

    private static let components = [
        Component(name: "sherpa-onnx", license: "Apache-2.0", use: "Runs the downloaded voice models on the device",
                  url: URL(string: "https://github.com/k2-fsa/sherpa-onnx")!),
        Component(name: "ONNX Runtime", license: "MIT", use: "Runs the neural networks behind those voices",
                  url: URL(string: "https://github.com/microsoft/onnxruntime")!),
        Component(name: "LiveKit Agents", license: "Apache-2.0", use: "Speech service code, translated into Swift",
                  url: URL(string: "https://github.com/livekit/agents")!, translated: true),
    ]

    var body: some View {
        Form {
            Section {
                ForEach(Self.components) { component in
                    if component.translated {
                        NavigationLink {
                            AcknowledgementsView()
                        } label: {
                            LabeledContent {
                                Text(verbatim: component.license)
                            } label: {
                                Text(component.name)
                                Text(component.use)
                            }
                        }
                    } else {
                        LabeledContent {
                            Link("GitHub", destination: component.url)
                        } label: {
                            Text(component.name)
                            Text(component.use)
                            Text(verbatim: component.license)
                        }
                    }
                }
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("sherpa-onnx carries parts of OpenFst, Kaldi, kaldi-native-fbank, kaldi-native-io, kaldi-decoder, kaldi-hmm-gmm, kaldifst and simple-sentencepiece (Apache-2.0), Eigen (MPL-2.0), KISS FFT (BSD-3-Clause), darts-clone and hclust-cpp with fastcluster (BSD-2-Clause), and utf8proc and nlohmann/json (MIT).")
                    Text("ONNX Runtime carries parts of ONNX and Abseil (Apache-2.0), Protocol Buffers and Core ML Tools (BSD-3-Clause), FlatBuffers (Apache-2.0), Eigen (MPL-2.0), Boost.Mp11 (BSL-1.0), cpuinfo (BSD-2-Clause), and Microsoft GSL, SafeInt, date and nlohmann/json (MIT); its ThirdPartyNotices file holds their full texts.")
                    Text("Each voice model you download comes with its own licence, shown beside it in Voices.")
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Licenses")
    }
}

/// The work the speech services' code is translated from: LiveKit Agents, with its notice and licence.
struct AcknowledgementsView: View {
    private static let project = URL(string: "https://github.com/livekit/agents")!

    /// The licence as it came with the project, word for word, with its hard-wrapped lines joined into
    /// paragraphs so it reads at any width.
    private var paragraphs: [String] {
        guard let url = Bundle.main.url(forResource: "LiveKitAgents-LICENSE", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return Self.reflowed(text)
    }

    static func reflowed(_ text: String) -> [String] {
        text.components(separatedBy: "\n\n").map { paragraph in
            paragraph.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
        }
        .filter { !$0.isEmpty }
    }

    var body: some View {
        Form {
            Section {
                LabeledContent {
                    Link("GitHub", destination: Self.project)
                } label: {
                    Text(verbatim: "LiveKit Agents")
                    Text(verbatim: "Copyright 2023-2026 LiveKit, Inc.")
                    Text(verbatim: "Apache-2.0")
                }
            } footer: {
                Text("How the app talks to speech services, cuts text for them, retries and keeps connections warm is translated into Swift from LiveKit Agents, and the LiveKit Inference token from LiveKit's Python SDK, both changed for reading books. No LiveKit library or WebRTC is built in. The app talks to LiveKit Cloud only if you connect LiveKit Inference in Voices with your own key.")
            }
            Section("Notice") {
                Text(verbatim: Self.notice).font(.footnote)
                #if !os(tvOS)
                    .textSelection(.enabled)
                #endif
            }
            let paragraphs = paragraphs
            if !paragraphs.isEmpty {
                Section("Apache License 2.0") {
                    ForEach(Array(paragraphs.enumerated()), id: \.offset) { _, paragraph in
                        Text(verbatim: paragraph).font(.footnote)
                        #if !os(tvOS)
                            .textSelection(.enabled)
                        #endif
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("LiveKit Agents")
    }

    private static let notice = """
        Copyright 2023 LiveKit, Inc.

        Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the License. You may obtain a copy of the License at

        http://www.apache.org/licenses/LICENSE-2.0

        Unless required by applicable law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and limitations under the License.
        """
}
