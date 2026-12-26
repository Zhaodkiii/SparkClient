//
//  OnboardingStartStep.swift
//  SparkClient
//
//  Created by 話 on 2026/8/13.
//

import SwiftUI

struct OnboardingStartStep: View {
    let onStart: () -> Void

    private let maxContentWidth: CGFloat = 520

    var body: some View {
        GeometryReader { viewport in
            let compact = viewport.size.height < 520

            ScrollView {
                VStack(spacing: compact ? 28 : 44) {
                    successHeader(compact: compact)
                    capabilities
                }
                .frame(maxWidth: maxContentWidth)
                .padding(.horizontal, OnboardingVisualStyle.horizontalPadding)
                .padding(.vertical, compact ? 16 : 24)
                .frame(maxWidth: .infinity, minHeight: viewport.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            footer
        }
        .background {
            LinearGradient(
                colors: [OnboardingVisualStyle.accent.opacity(0.12), .clear],
                startPoint: .top,
                endPoint: .center
            )
            .background(Color(.systemBackground))
            .ignoresSafeArea()
        }
        .navigationBarTitleDisplayMode(.inline)
    }

    private func successHeader(compact: Bool) -> some View {
        let diameter: CGFloat = compact ? 72 : 96

        return VStack(spacing: compact ? 16 : 24) {
            Image(systemName: "checkmark")
                .font(.system(size: diameter * 0.46, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: diameter, height: diameter)
                .background(OnboardingVisualStyle.accent.gradient, in: Circle())
                .padding(12)
                .background(OnboardingVisualStyle.accentSoft, in: Circle())
                .accessibilityHidden(true)

            VStack(spacing: 8) {
                Text(L10n.text("onboarding.start.title"))
                    .font(.largeTitle.bold())
                    .accessibilityAddTraits(.isHeader)

                Text(L10n.text("onboarding.start.subtitle"))
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
        }
    }

    private var capabilities: some View {
        VStack(alignment: .leading, spacing: 24) {
            OnboardingStartCapabilityRow(
                icon: "person.2.fill",
                title: L10n.text("onboarding.start.members.title"),
                subtitle: L10n.text("onboarding.start.members.subtitle")
            )
            OnboardingStartCapabilityRow(
                icon: "doc.text.magnifyingglass",
                title: L10n.text("onboarding.start.reports.title"),
                subtitle: L10n.text("onboarding.start.reports.subtitle")
            )
            OnboardingStartCapabilityRow(
                icon: "pills.fill",
                title: L10n.text("onboarding.start.medication.title"),
                subtitle: L10n.text("onboarding.start.medication.subtitle")
            )
        }
    }

    private var footer: some View {
        let buttonTitle = Text(L10n.text("onboarding.action.enter"))

        return VStack(spacing: 20) {
            HStack(spacing: 10) {
                ForEach(OnboardingStep.activeSteps, id: \.self) { step in
                    Capsule()
                        .fill(OnboardingVisualStyle.accent.opacity(step == .start ? 1 : 0.15))
                        .frame(maxWidth: step == .start ? 62 : 42)
                }
            }
            .frame(height: 6)
            .accessibilityHidden(true)

            Button(action: onStart) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        buttonTitle
                        Image(systemName: "arrow.forward")
                            .accessibilityHidden(true)
                    }
                    buttonTitle
                }
                .font(.headline)
                .multilineTextAlignment(.center)
                .foregroundStyle(.white)
                .padding(12)
                .frame(maxWidth: .infinity, minHeight: 58)
                .background {
                    RoundedRectangle(cornerRadius: OnboardingVisualStyle.buttonCornerRadius, style: .continuous)
                        .fill(OnboardingVisualStyle.accent)
                        .brightness(-0.15)
                }
            }
            .buttonStyle(OnboardingStartPrimaryButtonStyle())
        }
        .frame(maxWidth: maxContentWidth)
        .padding(.horizontal, OnboardingVisualStyle.horizontalPadding)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity)
        .background(Color(.systemBackground))
    }
}

private struct OnboardingStartCapabilityRow: View {
    let icon: String
    let title: String
    let subtitle: String

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            if !dynamicTypeSize.isAccessibilitySize {
                Image(systemName: icon)
                    .font(.title3.weight(.medium))
                    .foregroundStyle(OnboardingVisualStyle.accent)
                    .frame(width: 48, height: 48)
                    .background(OnboardingVisualStyle.accentSoft, in: RoundedRectangle(cornerRadius: 15))
                    .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.headline)
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct OnboardingStartPrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .opacity(configuration.isPressed ? 0.95 : 1)
            .animation(.spring(response: 0.28, dampingFraction: 0.82), value: configuration.isPressed)
    }
}
