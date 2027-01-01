import Foundation
import SSHCoreBridge
import SwiftUI

struct InteractiveChallenge: Identifiable {
  let sessionID: UUID
  let requestID: UInt64
  let target: ConnectionTarget
  let name: String
  let instructions: String
  let prompts: [AuthenticationPrompt]
  let requestedAt = Date()
  var id: String { "\(sessionID.uuidString).\(requestID)" }
}

struct InteractiveAuthenticationSheet: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(WorkspaceState.self) private var workspace
  let challenge: InteractiveChallenge
  var onSubmit: (([String]?) -> Void)? = nil
  @FocusState private var focusedPrompt: Int?
  @State private var submitted = false
  @State private var responses: [String] = []

  var body: some View {
    NavigationStack {
      Form {
        Section {
          Text(
            verbatim:
              "\(challenge.target.username)@\(challenge.target.host):\(challenge.target.port)"
          )
          .font(.system(.body, design: .monospaced).weight(.medium))
          .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
          HStack {
            Text(
              verbatim: String(format: preferences.text("route.round"), Int(challenge.requestID)))
            Spacer()
            Copy("route.waiting")
            Text(challenge.requestedAt, style: .timer).monospacedDigit().fixedSize()
          }.font(.callout).foregroundStyle(.secondary)
          Copy("ssh.interactive.notice").foregroundStyle(.secondary)
          if !challenge.name.isEmpty { Text(verbatim: challenge.name) }
          if !challenge.instructions.isEmpty { Text(verbatim: challenge.instructions) }
        }
        ForEach(Array(challenge.prompts.enumerated()), id: \.offset) { index, prompt in
          if index < responses.count {
            let binding = Binding(
              get: { responses.indices.contains(index) ? responses[index] : "" },
              set: {
                if responses.indices.contains(index) && !submitted {
                  responses[index] = String($0.prefix(2048))
                }
              })
            VStack(alignment: .leading, spacing: 6) {
              Text(verbatim: prompt.prompt)
                .font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(true)
              if prompt.echo {
                TextField(text: binding) { Text(verbatim: prompt.prompt) }.autocorrectionDisabled()
                  .labelsHidden().focused($focusedPrompt, equals: index)
              } else {
                SecureField(text: binding) { Text(verbatim: prompt.prompt) }.labelsHidden()
                  .focused($focusedPrompt, equals: index)
              }
            }
            .onSubmit {
              if index + 1 < responses.count {
                focusedPrompt = index + 1
              } else {
                submit(responses)
              }
            }
          }
        }
      }
      .formStyle(.grouped)
      .navigationTitle(preferences.text("ssh.interactive.title"))
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(preferences.text("action.cancel")) { submit(nil) }.keyboardShortcut(.cancelAction)
        }
        ToolbarItem(placement: .confirmationAction) {
          Button(preferences.text("ssh.interactive.respond")) { submit(responses) }
            .keyboardShortcut(.defaultAction)
            .disabled(responses.count != challenge.prompts.count)
            .accessibilityIdentifier("authenticationRespond")
        }
      }
    }
    .task(id: challenge.id) {
      responses = Array(repeating: "", count: challenge.prompts.count)
      submitted = false
      await Task.yield()
      if !Task.isCancelled, !responses.isEmpty { focusedPrompt = 0 }
    }
    .onDisappear { responses.removeAll() }
    .interactiveDismissDisabled()
    #if os(macOS)
      .frame(minWidth: 500, idealWidth: 580, minHeight: 320, idealHeight: 440)
    #endif
  }
  private func submit(_ answers: [String]?) {
    guard !submitted, answers == nil || answers?.count == challenge.prompts.count else { return }
    submitted = true
    if let onSubmit {
      onSubmit(answers)
    } else {
      workspace.answerAuthentication(challenge, responses: answers)
    }
    responses.removeAll()
  }
}
