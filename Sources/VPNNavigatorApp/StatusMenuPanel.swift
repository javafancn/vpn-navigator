import SwiftUI
import VPNNavigatorCore

struct StatusMenuPanel: View {
    let title: String
    let profile: String
    let connected: Bool
    let connecting: Bool
    let warning: Bool
    let enabled: Bool
    let download: String
    let upload: String
    let received: String
    let sent: String
    let toggle: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var buttonTitle: String {
        connected ? L10n.text("断开 VPN") : connecting ? L10n.text("取消连接") : L10n.text("连接 VPN")
    }

    private var colors: [Color] {
        if warning { return [Color(red: 0.71, green: 0.31, blue: 0.03), .brown] }
        if connected || connecting {
            return [Color(red: 0.04, green: 0.37, blue: 0.94), GlassPalette.blue, GlassPalette.cyan]
        }
        return [Color(red: 0.27, green: 0.35, blue: 0.45), Color(red: 0.39, green: 0.49, blue: 0.6)]
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: "VPN NAVIGATOR").font(.system(size: 11, weight: .semibold)).tracking(1)
                    HStack(spacing: 7) {
                        if warning {
                            Image(systemName: "exclamationmark.triangle.fill")
                        } else if connecting && !reduceMotion {
                            ProgressView().controlSize(.small).environment(\.colorScheme, .dark)
                        } else {
                            Circle().fill(connected ? Color.green : .clear)
                                .overlay(Circle().stroke(.white.opacity(connected ? 0.35 : 0.85), lineWidth: 2))
                                .frame(width: 12, height: 12)
                        }
                        Text(title).font(.system(size: 25, weight: .bold))
                            .lineLimit(2).minimumScaleFactor(0.53)
                    }.frame(height: 34)
                    Text(profile).font(.system(size: 13)).lineLimit(1).truncationMode(.middle).help(profile)
                }
                Spacer(minLength: 0)
                Button(action: toggle) {
                    Text(buttonTitle).font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color(red: 0.03, green: 0.35, blue: 0.79))
                        .padding(.horizontal, 10).padding(.vertical, 8)
                        .background(.white, in: RoundedRectangle(cornerRadius: 8))
                }.buttonStyle(.plain).fixedSize().disabled(!enabled).opacity(enabled ? 1 : 0.6)
            }
            .foregroundStyle(.white).padding(.horizontal, 14)
            .frame(maxWidth: .infinity).frame(height: 106)
            .background(alignment: .trailing) {
                Image(systemName: "location.north.circle.fill").resizable()
                    .frame(width: 142, height: 142).foregroundStyle(.white.opacity(0.1)).offset(x: 18)
            }
            .background(LinearGradient(colors: colors, startPoint: .bottomLeading, endPoint: .topTrailing))
            .clipShape(RoundedRectangle(cornerRadius: 11))
            HStack(spacing: 6) {
                metric("arrow.down", L10n.text("下载"), download, L10n.text("累计接收"), received)
                metric("arrow.up", L10n.text("上传"), upload, L10n.text("累计发送"), sent)
            }.padding(.horizontal, 3)
        }.padding(.horizontal, 6).padding(.top, 3).frame(width: 278)
    }

    private func metric(_ icon: String, _ label: String, _ rate: String, _ total: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 3) { Image(systemName: icon); Text(label) }
            Text(rate).font(.system(size: 15, weight: .semibold)).foregroundStyle(.primary)
            Text(total + " " + value)
        }
        .font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
        .lineLimit(1).minimumScaleFactor(0.75).frame(maxWidth: .infinity, alignment: .leading)
        .padding(8).background(.background.opacity(0.55), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(.primary.opacity(0.1)))
        .accessibilityElement(children: .combine)
    }
}
