import SwiftUI
import SymphonyBarCore

/// What a host or a VM used over the last day, on one line under it, and each warning of it that stands on one of its own;
/// nothing for one nothing was read of.
struct InfrastructureUsageLines<Lead: View>: View {
    /// The host's id, or the VM's name on its Mac.
    let name: String
    let usage: InfrastructurePage.UsageRow?
    let warnings: [InfrastructurePage.UsageWarningRow]
    /// What stands before each line, as wide as what the row above has before its name.
    @ViewBuilder let lead: () -> Lead

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.s1) {
            if let usage {
                HStack(spacing: DesignTokens.Space.s3) {
                    lead()
                    if let cpu = usage.cpu { day(InfrastructurePage.cpuTitle, cpu) }
                    if let memory = usage.memory { day(InfrastructurePage.memoryTitle, memory) }
                }
                .qaName("infrastructure-usage-" + QAElementNames.slug(name))
            }
            ForEach(warnings) { warning in
                HStack(spacing: DesignTokens.Space.s3) {
                    lead()
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(DesignTokens.Status.problem.color.color)
                        .accessibilityHidden(true)
                    Text(warning.sentence)
                        .foregroundStyle(DesignTokens.TextColor.primary.color)
                        .truncationMode(.tail)
                        .help(warning.sentence)
                    Spacer(minLength: DesignTokens.Space.s2)
                    if let since = warning.since {
                        Text(since)
                            .foregroundStyle(DesignTokens.TextColor.secondary.color)
                            .monospacedDigit()
                            .fixedSize()
                    }
                }
                // Its end is where the words of a row's button end.
                .padding(.trailing, DesignTokens.ReposPage.rowControl.padding)
                .accessibilityElement(children: .combine)
                .qaName("infrastructure-usage-warning-" + QAElementNames.slug(name))
            }
        }
        .textStyle(.body)
        .lineLimit(1)
    }

    private func day(_ title: String, _ used: RepoInfrastructure.ServiceRow.Usage) -> some View {
        HStack(spacing: DesignTokens.Space.s2) {
            Text(title).foregroundStyle(DesignTokens.TextColor.secondary.color)
            UsageCell(usage: used)
        }
        .fixedSize()
        .padding(.trailing, DesignTokens.Space.s4)
    }
}
