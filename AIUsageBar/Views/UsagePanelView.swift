import SwiftUI

struct UsagePanelView: View {

    @ObservedObject var viewModel: UsageViewModel
    @ObservedObject var updater: AppUpdater
    @StateObject private var windowCoordinator = WindowCoordinator()
    @State private var isPanelVisible = false

    var body: some View {

        VStack(alignment: .leading, spacing: 14) {

            HStack {

                Text("AIUsageBar")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)

                Spacer()

                ZStack {
                    Button {

                        Task {
                            await viewModel.refreshAll(trigger: .userInitiated)
                        }

                    } label: {

                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(Theme.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .help(L10n.refreshUsage)
                    .accessibilityLabel(L10n.refreshUsage)
                    .accessibilityHidden(viewModel.isLoading)
                    .opacity(viewModel.isLoading ? 0 : 1)
                    .allowsHitTesting(!viewModel.isLoading)

                    ProgressView()
                        .scaleEffect(0.7)
                        .opacity(viewModel.isLoading ? 1 : 0)
                        .accessibilityLabel(L10n.refreshingUsage)
                        .accessibilityHidden(!viewModel.isLoading)
                }
                .frame(width: 18, height: 18)
                .animation(.easeInOut(duration: 0.25), value: viewModel.isLoading)


                Button {

                    openSettings()

                } label: {

                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(Theme.textSecondary)
                }
                .buttonStyle(.plain)
                .help(L10n.settingsTitle)
                .accessibilityLabel(L10n.settingsTitle)

            }


            ForEach(providerVisibility.visibleProviders, id: \.self) { provider in
                providerCard(for: provider)
            }

            if providerVisibility.shouldShowSetupState {
                setupState
            }


            if !viewModel.statusMessage.isEmpty {

                Text(viewModel.statusMessage)
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.textSecondary)
                    .transition(.opacity)
            }


            Text(lastUpdatedText)
                .font(.system(size: 10))
                .foregroundStyle(Theme.textSecondary.opacity(0.75))
                .contentTransition(.opacity)
                .animation(.easeInOut(duration: 0.25), value: viewModel.lastUpdated)

        }
        .padding(14)
        .frame(width: 300)

        .background {

            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Theme.background)
                .overlay {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .stroke(Color.white.opacity(0.08), lineWidth: 1)
                        .accessibilityHidden(true)
                }
                .accessibilityHidden(true)
                .shadow(color: .black.opacity(0.32), radius: 24, y: 12)
        }
        .opacity(isPanelVisible ? 1 : 0)
        .animation(.easeOut(duration: 0.2), value: isPanelVisible)
        .animation(.easeInOut(duration: 0.25), value: viewModel.statusMessage)
        .onAppear {
            isPanelVisible = true
        }
        .onDisappear {
            isPanelVisible = false
        }

        .task {

            await viewModel.refreshAll()

        }
    }


    private var providerVisibility: ProviderVisibilityPolicy {
        // Authentication comes from the existing Keychain-backed session state.
        ProviderVisibilityPolicy(
            chatGPTSessionToken: viewModel.chatGPTSessionToken,
            claudeSessionKey: viewModel.claudeSessionKey,
            grokSessionToken: viewModel.grokSessionToken,
            isAntigravityEnabled: viewModel.antigravityEnabled
        )
    }


    @ViewBuilder
    private func providerCard(for provider: UsageProvider) -> some View {
        switch provider {
        case .chatGPT:
            providerCard(
                title: "ChatGPT",
                info: viewModel.chatGPT,
                supportsWeeklyQuota: viewModel.chatGPT.weeklyAvailable || viewModel.chatGPT.weeklyUnavailable,
                showsSessionRow: true,
                sessionRowLabel: L10n.windowLabel(viewModel.chatGPT.sessionWindowLabel),
                sessionAccessibilityLabel: L10n.windowLabel(viewModel.chatGPT.sessionWindowLabel),
                weeklyRowLabel: L10n.windowLabel(viewModel.chatGPT.weeklyWindowLabel),
                weeklyAccessibilityLabel: L10n.windowLabel(viewModel.chatGPT.weeklyWindowLabel)
            )

        case .claude:
            providerCard(
                title: "Claude",
                info: viewModel.claude,
                supportsWeeklyQuota: viewModel.claude.weeklyAvailable || viewModel.claude.weeklyUnavailable,
                showsSessionRow: true,
                sessionRowLabel: L10n.windowLabel(viewModel.claude.sessionWindowLabel),
                sessionAccessibilityLabel: L10n.windowLabel(viewModel.claude.sessionWindowLabel),
                weeklyRowLabel: L10n.windowLabel(viewModel.claude.weeklyWindowLabel),
                weeklyAccessibilityLabel: L10n.windowLabel(viewModel.claude.weeklyWindowLabel)
            )

        case .grok:
            let presentation = GrokCardPresentation.from(viewModel.grok)
            ModernCard(
                title: "Grok",
                session: nil,
                sessionRowLabel: nil,
                sessionAccessibilityLabel: "",
                weekly: presentation.weeklyPercent,
                weeklyRowLabel: L10n.weekly,
                weeklyAccessibilityLabel: L10n.weekly,
                weeklyUnavailableText: presentation.weeklyUnavailableText,
                reset: presentation.weeklyResetText ?? "",
                footnotes: viewModel.grok.isLoaded
                    ? [viewModel.grok.providerFreshnessCaption(),
                       viewModel.grok.unavailableReason.map { L10n.windowDataUnavailable + " · " + $0.localizedDescription }].compactMap { $0 }
                    : [viewModel.grok.errorMessage ?? L10n.updating]
            )

        case .antigravity:
            antigravityCard(info: viewModel.antigravity)
        }
    }

    @ViewBuilder
    private func antigravityCard(info: UsageInfo) -> some View {
        let presentation = AntigravityCardPresentation.from(info)
        if let stateText = presentation.stateText {
            VStack(alignment: .leading, spacing: 6) {
                Text("Antigravity")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)

                Text(stateText)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                if !presentation.footnotes.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(presentation.footnotes.indices, id: \.self) { index in
                            Text(presentation.footnotes[index])
                                .font(.system(size: 10))
                                .foregroundStyle(Theme.textSecondary.opacity(0.8))
                                .lineLimit(1)
                        }
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 21, style: .continuous)
                    .fill(Theme.card.opacity(0.96))
                    .overlay {
                        RoundedRectangle(cornerRadius: 21, style: .continuous)
                            .stroke(
                                LinearGradient(
                                    colors: [
                                        Theme.purple.opacity(0.28),
                                        Theme.pink.opacity(0.12)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: 1
                            )
                            .accessibilityHidden(true)
                    }
                    .accessibilityHidden(true)
            }
            .shadow(color: Theme.purple.opacity(0.16), radius: 18, y: 8)
        } else {
            ModernCard(
                title: "Antigravity",
                session: presentation.sessionPercent,
                sessionRowLabel: L10n.windowLabel(info.sessionWindowLabel),
                sessionAccessibilityLabel: L10n.windowLabel(info.sessionWindowLabel),
                weekly: presentation.weeklyPercent,
                weeklyRowLabel: L10n.windowLabel(info.weeklyWindowLabel),
                weeklyAccessibilityLabel: L10n.windowLabel(info.weeklyWindowLabel),
                weeklyUnavailableText: presentation.weeklyUnavailableText,
                reset: presentation.resetText,
                footnotes: presentation.footnotes
            )
        }
    }


    private var setupState: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.notConnected)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)

            Text(L10n.setupHint)
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            Button(L10n.goToSettings) {
                openSettings()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .frame(maxWidth: .infinity, alignment: .center)
            .accessibilityLabel(L10n.goToSettings)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 21, style: .continuous)
                .fill(Theme.card.opacity(0.96))
                .overlay {
                    RoundedRectangle(cornerRadius: 21, style: .continuous)
                        .stroke(Color.white.opacity(0.08), lineWidth: 1)
                        .accessibilityHidden(true)
                }
                .accessibilityHidden(true)
        }
    }



    @ViewBuilder
    private func providerCard(
        title: String,
        info: UsageInfo,
        supportsWeeklyQuota: Bool,
        showsSessionRow: Bool,
        sessionRowLabel: String?,
        sessionAccessibilityLabel: String,
        weeklyRowLabel: String,
        weeklyAccessibilityLabel: String
    ) -> some View {

        let info = info.current()
        let weeklyRow = OptionalMeterRowBinding(
            isSupported: supportsWeeklyQuota,
            info: info,
            unavailableText: L10n.windowDataUnavailable + (info.weeklyUnavailableReason.map { " · " + $0.localizedDescription } ?? ""),
            resetText: nil
        )

        if info.isLoaded {

            ModernCard(
                title: title,
                session: showsSessionRow ? info.sessionPercent : nil,
                sessionRowLabel: sessionRowLabel,
                sessionAccessibilityLabel: sessionAccessibilityLabel,
                weekly: weeklyRow.percent,
                weeklyRowLabel: weeklyRowLabel,
                weeklyAccessibilityLabel: weeklyAccessibilityLabel,
                weeklyUnavailableText: weeklyRow.unavailableText,
                reset: info.cardResetText,
                footnotes: [info.providerFreshnessCaption(),
                    info.unavailableReason.map { L10n.windowDataUnavailable + " · " + $0.localizedDescription }].compactMap { $0 }
            )

        } else if let error = info.errorMessage {

            VStack(alignment: .leading) {

                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)

                Text(L10n.windowDataUnavailable + (info.unavailableReason.map { " · " + $0.localizedDescription } ?? ""))
                    .font(.caption)
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.pink)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 21, style: .continuous)
                    .fill(Theme.card.opacity(0.96))
                    .overlay {
                        RoundedRectangle(cornerRadius: 21, style: .continuous)
                            .stroke(Theme.pink.opacity(0.28), lineWidth: 1)
                            .accessibilityHidden(true)
                    }
                    .accessibilityHidden(true)
            }
            .shadow(color: Theme.pink.opacity(0.10), radius: 16, y: 7)

        } else {

            ModernCard(
                title: title,
                session: nil,
                sessionRowLabel: sessionRowLabel,
                sessionAccessibilityLabel: sessionAccessibilityLabel,
                weekly: nil,
                weeklyRowLabel: weeklyRowLabel,
                weeklyAccessibilityLabel: weeklyAccessibilityLabel,
                weeklyUnavailableText: nil,
                reset: "",
                footnotes: [L10n.updating]

            )
        }
    }



    private var lastUpdatedText: String {

        guard let date = viewModel.lastUpdated else {

            return L10n.notUpdatedYet
        }

        let time = date.formatted(.dateTime.hour().minute())
        return L10n.updatedAt(time)
    }



    private func openSettings() {

        let coordinator = windowCoordinator
        let model = viewModel


        coordinator.showSettings(

            viewModel: model,
            updater: updater,


            onLoginClaude: {

                coordinator.showClaudeLogin { credential in

                    model.setClaudeSessionKey(credential.value)
                    model.statusMessage = L10n.loginSucceeded("Claude")

                    Task {
                        await model.refreshAll()
                    }
                }
            },


            onLoginChatGPT: {

                coordinator.showChatGPTLogin { credential in

                    model.setChatGPTCredential(credential)
                    model.statusMessage = L10n.loginSucceeded("ChatGPT")

                    Task {
                        await model.refreshAll()
                    }
                }
            },


            onLoginGrok: {

                coordinator.showGrokLogin { credential in

                    model.setGrokCredential(credential)
                    model.statusMessage = L10n.loginSucceeded("Grok")
                }
            }
        )
    }
}

struct OptionalMeterRowBinding: Equatable {
    let percent: Int?
    let unavailableText: String?
    let resetText: String?

    init(
        isSupported: Bool,
        info: UsageInfo,
        unavailableText: String,
        resetText: String?
    ) {
        guard isSupported else {
            percent = nil
            self.unavailableText = nil
            self.resetText = nil
            return
        }

        guard !info.weeklyUnavailable else {
            percent = nil
            self.unavailableText = unavailableText
            self.resetText = nil
            return
        }

        percent = info.weeklyPercent
        self.unavailableText = nil
        self.resetText = resetText
    }
}
