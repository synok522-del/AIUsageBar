import SwiftUI
import AppKit

struct MenuBarStatusView: View {
    @ObservedObject var viewModel: UsageViewModel

    var body: some View {
        ZStack {
            if providerVisibility.shouldShowSetupState {
                Image(nsImage: setupStatusImage)
                    .renderingMode(.template)
                    .foregroundStyle(.primary)
                    .frame(width: 16, height: 16)
                    .fixedSize()
                    .accessibilityHidden(true)
            } else {
                Image(nsImage: statusImage)
                    .renderingMode(.template)
                    .foregroundStyle(.primary)
                    .frame(width: menuBarImageSize.width, height: menuBarImageSize.height)
                    .fixedSize()
                    .accessibilityHidden(true)

                VStack(spacing: 2) {
                    ForEach(providerVisibility.visibleProviders, id: \.self) { provider in
                        accessibilityBar(for: provider)
                    }
                }
            }

            if providerVisibility.shouldShowSetupState {
                Rectangle()
                    .fill(.clear)
                    .frame(width: 16, height: 16)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(menuBarHelpText)
                    .accessibilityValue(L10n.notConnected)
            }
        }
        .frame(
            width: providerVisibility.shouldShowSetupState ? 16 : menuBarImageSize.width,
            height: providerVisibility.shouldShowSetupState ? 16 : menuBarImageSize.height
        )
        .fixedSize(horizontal: true, vertical: true)
        .accessibilityElement(children: .contain)
        .help(menuBarHelpText)
        .task {
            await viewModel.refreshAll()
        }
    }

    private var providerVisibility: ProviderVisibilityPolicy {
        ProviderVisibilityPolicy(
            chatGPTSessionToken: viewModel.chatGPTSessionToken,
            claudeSessionKey: viewModel.claudeSessionKey,
            grokSessionToken: viewModel.grokSessionToken,
            isAntigravityEnabled: viewModel.antigravityEnabled
        )
    }

    private var menuBarImageSize: (width: CGFloat, height: CGFloat) {
        MenuBarStatusLayout.imageSize(
            providerCount: providerVisibility.visibleProviders.count
        )
    }

    private var menuBarHelpText: String {
        providerVisibility.shouldShowSetupState
            ? L10n.notConnected
            : providerVisibility.menuBarHelpText
    }

    private var setupStatusImage: NSImage {
        let imageSize = NSSize(width: 16, height: 16)
        let image = NSImage(size: imageSize)

        image.lockFocus()
        defer {
            image.unlockFocus()
        }

        let barWidth: CGFloat = 13
        let barHeight: CGFloat = 2
        let barX = (imageSize.width - barWidth) / 2

        NSColor.black.setFill()
        for barY in [1, 13] {
            NSBezierPath(
                roundedRect: NSRect(
                    x: barX,
                    y: CGFloat(barY),
                    width: barWidth,
                    height: barHeight
                ),
                xRadius: barHeight / 2,
                yRadius: barHeight / 2
            ).fill()
        }

        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 9, weight: .semibold),
            .foregroundColor: NSColor.black
        ]
        let questionMark = "?"
        let questionMarkSize = questionMark.size(withAttributes: attributes)
        questionMark.draw(
            at: NSPoint(
                x: (imageSize.width - questionMarkSize.width) / 2,
                y: (imageSize.height - questionMarkSize.height) / 2
            ),
            withAttributes: attributes
        )

        image.isTemplate = true
        return image
    }

    private var statusImage: NSImage {
        let visibleProviders = providerVisibility.visibleProviders
        let providerCount = visibleProviders.count
        let layoutSize = MenuBarStatusLayout.imageSize(providerCount: providerCount)
        let barHeight = MenuBarStatusLayout.barHeight(providerCount: providerCount)
        let imageSize = NSSize(width: layoutSize.width, height: layoutSize.height)
        let image = NSImage(size: imageSize)

        image.lockFocus()
        defer {
            image.unlockFocus()
        }

        for (index, provider) in visibleProviders.enumerated() {
            drawBar(
                atY: MenuBarStatusLayout.barY(
                    index: index,
                    providerCount: providerCount,
                    imageHeight: imageSize.height,
                    barHeight: barHeight
                ),
                provider: provider,
                info: usageInfo(for: provider),
                imageSize: imageSize,
                barHeight: barHeight
            )
        }

        image.isTemplate = true
        return image
    }

    private func usageInfo(for provider: UsageProvider) -> UsageInfo {
        switch provider {
        case .chatGPT:
            return viewModel.chatGPT
        case .claude:
            return viewModel.claude
        case .grok:
            return viewModel.grok
        case .antigravity:
            return viewModel.antigravity
        }
    }

    private func drawBar(
        atY y: CGFloat,
        provider: UsageProvider,
        info: UsageInfo,
        imageSize: NSSize,
        barHeight: CGFloat
    ) {
        let percent = menuBarPercent(provider: provider, info: info)
        let barWidth = imageSize.width

        NSColor.black.withAlphaComponent(0.55).setFill()
        NSBezierPath(
            roundedRect: NSRect(
                x: 0,
                y: y,
                width: barWidth,
                height: barHeight
            ),
            xRadius: barHeight / 2,
            yRadius: barHeight / 2
        ).fill()

        guard let percent else {
            return
        }

        let fillWidth = max(2, barWidth * CGFloat(percent) / 100)
        NSColor.black.setFill()
        NSBezierPath(
            roundedRect: NSRect(
                x: 0,
                y: y,
                width: fillWidth,
                height: barHeight
            ),
            xRadius: barHeight / 2,
            yRadius: barHeight / 2
        ).fill()
    }

    @ViewBuilder
    private func accessibilityBar(for provider: UsageProvider) -> some View {
        switch provider {
        case .chatGPT:
            accessibilityBar(label: "ChatGPT", info: viewModel.chatGPT, provider: .chatGPT)
        case .claude:
            accessibilityBar(label: "Claude", info: viewModel.claude, provider: .claude)
        case .grok:
            accessibilityBar(label: "Grok", info: viewModel.grok, provider: .grok)
        case .antigravity:
            accessibilityBar(label: "Antigravity", info: viewModel.antigravity, provider: .antigravity)
        }
    }

    private func accessibilityBar(
        label: String,
        info: UsageInfo,
        provider: UsageProvider
    ) -> some View {
        let barHeight = MenuBarStatusLayout.barHeight(
            providerCount: providerVisibility.visibleProviders.count
        )

        return Rectangle()
            .fill(.clear)
            .frame(width: menuBarImageSize.width, height: barHeight)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L10n.remainingUsageA11y(label))
            .accessibilityValue(
                Self.accessibilityValue(for: provider, info: info)
            )
    }

    static func accessibilityValue(
        for provider: UsageProvider,
        info: UsageInfo,
        now: Date = Date()
    ) -> String {
        info.menuBarRemainingPercent(for: provider, now: now).map { "\($0)%" } ?? L10n.notLoaded
    }

    private func menuBarPercent(provider: UsageProvider, info: UsageInfo) -> Int? {
        info.menuBarRemainingPercent(for: provider)
    }
}
